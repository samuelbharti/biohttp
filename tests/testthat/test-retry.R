# Retry needs a real server.
#
# httr2::local_mocked_responses() replaces the transport below the retry loop,
# so a mocked 503 is delivered exactly once no matter what max_tries says. Every
# other test file mocks, which means retry was the one piece of req_defaults()
# that nothing exercised. These tests run a local webfakes server instead, so
# they are still offline and still safe on a machine with no network.
#
# What they are really guarding: req_defaults() disarms req_error() so that
# perform() can classify a non-2xx instead of catching a condition. Disarming
# error handling is unusual enough that it is worth proving it did not also
# switch off retry.

app_process <- function() {
  skip_if_not_installed("webfakes")
  # Every server here is 127.0.0.1, so a pause one test records would hold up
  # the next.
  ratelimit_reset()

  app <- webfakes::new_app()
  app$locals$flaky <- 0L
  app$locals$dead <- 0L

  # Fails twice, then succeeds. A retry policy of three or more tries should
  # get through; anything less should not.
  app$get("/flaky", function(req, res) {
    req$app$locals$flaky <- req$app$locals$flaky + 1L
    n <- req$app$locals$flaky
    code <- if (n < 3L) 503L else 200L
    res$set_status(code)$send_json(list(attempts = n), auto_unbox = TRUE)
  })

  # Too slow the first time, quick after. Only a retry on a transport failure
  # gets an answer out of it. The server handles one request at a time, so the
  # first wait has ended before httr2's backoff (at least 1 second) is over.
  app$locals$slow <- 0L
  app$get("/slow", function(req, res) {
    req$app$locals$slow <- req$app$locals$slow + 1L
    if (req$app$locals$slow == 1L) {
      Sys.sleep(1)
    }
    res$set_status(200)$send_json(
      list(attempts = req$app$locals$slow),
      auto_unbox = TRUE
    )
  })

  app$locals$always503 <- 0L
  app$get("/always503", function(req, res) {
    req$app$locals$always503 <- req$app$locals$always503 + 1L
    res$set_status(503)$send_json(list(), auto_unbox = TRUE)
  })

  app$locals$limited <- 0L
  app$get("/limited", function(req, res) {
    req$app$locals$limited <- req$app$locals$limited + 1L
    res$set_header("Retry-After", "3600")
    res$set_status(429)$send_json(list(), auto_unbox = TRUE)
  })

  app$get("/dead", function(req, res) {
    req$app$locals$dead <- req$app$locals$dead + 1L
    res$set_status(404)$send_json(
      list(attempts = req$app$locals$dead),
      auto_unbox = TRUE
    )
  })

  # The counters live in the server process, so the parent reads them back over
  # HTTP rather than sharing a variable.
  app$get("/count", function(req, res) {
    res$set_status(200)$send_json(
      list(
        flaky = req$app$locals$flaky,
        dead = req$app$locals$dead,
        limited = req$app$locals$limited,
        always503 = req$app$locals$always503
      ),
      auto_unbox = TRUE
    )
  })

  webfakes::new_app_process(app)
}

seen <- function(proc) {
  resp <- httr2::req_perform(httr2::request(proc$url("/count")))
  httr2::resp_body_json(resp)
}

test_that("a transient 503 is retried even though req_error is disarmed", {
  proc <- app_process()
  on.exit(try(proc$stop(), silent = TRUE), add = TRUE)
  breaker_reset()
  cache_reset()
  transport_stats_reset()

  res <- perform(
    req_defaults(
      httr2::request(proc$url("/flaky")),
      max_tries = 4,
      timeout = 10
    ),
    "Flaky"
  )

  expect_identical(res$status, "ok")
  expect_equal(seen(proc)$flaky, 3)
  # Two retries inside httr2, both counted.
  st <- transport_stats()
  expect_identical(st$dispatched, 3L)
  expect_identical(st$retried, 2L)
  transport_stats_reset()
})

test_that("a timeout is retried in a single call (#59)", {
  # The server is busy with the first request for a second, so the retry has
  # to wait longer than that.
  withr::local_envvar(BIOHTTP_RETRY_BASE_PAUSE = "1.5")
  proc <- app_process()
  on.exit(try(proc$stop(), silent = TRUE), add = TRUE)
  breaker_reset()
  cache_reset()

  transport_stats_reset()
  req <- req_defaults(
    httr2::request(proc$url("/slow")),
    max_tries = 2,
    timeout = 0.3
  )

  res <- perform(req, "Slow")

  expect_identical(res$status, "ok")
  expect_equal(res$data$attempts, 2)
  st <- transport_stats()
  expect_identical(st$dispatched, 2L)
  expect_identical(st$retried, 1L)
  transport_stats_reset()
})

test_that("a call that keeps failing sends max_tries requests, no more", {
  proc <- app_process()
  on.exit(try(proc$stop(), silent = TRUE), add = TRUE)
  breaker_reset()
  cache_reset()
  transport_stats_reset()

  res <- perform(
    req_defaults(
      httr2::request(proc$url("/always503")),
      max_tries = 2,
      timeout = 10
    ),
    "Down"
  )

  expect_identical(res$http, 503L)
  expect_equal(seen(proc)$always503, 2)
  st <- transport_stats()
  expect_identical(st$dispatched, 2L)
  expect_identical(st$retried, 1L)
  transport_stats_reset()
  ratelimit_reset()
})

test_that("a Retry-After past the ceiling comes back at once (#58)", {
  proc <- app_process()
  on.exit(try(proc$stop(), silent = TRUE), add = TRUE)
  breaker_reset()
  cache_reset()

  started <- Sys.time()
  res <- perform(
    req_defaults(
      httr2::request(proc$url("/limited")),
      max_tries = 3,
      timeout = 10
    ),
    "Limited"
  )

  expect_identical(res$status, "rate_limited")
  expect_equal(res$retry_after, 3600)
  expect_equal(seen(proc)$limited, 1)
  expect_lt(as.numeric(Sys.time() - started, units = "secs"), 10)
  ratelimit_reset()
})

test_that("a 404 is not retried, because it is a settled answer", {
  proc <- app_process()
  on.exit(try(proc$stop(), silent = TRUE), add = TRUE)
  breaker_reset()
  cache_reset()

  res <- perform(
    req_defaults(
      httr2::request(proc$url("/dead")),
      max_tries = 4,
      timeout = 10
    ),
    "Dead"
  )

  # Retrying a 404 spends someone else's capacity for an answer that will not
  # change.
  expect_identical(res$status, "no_data")
  expect_equal(seen(proc)$dead, 1)
})

test_that("a real round trip through get_json returns a parsed body", {
  # End to end against a real socket: assemble, perform, parse, cache.
  proc <- app_process()
  on.exit(try(proc$stop(), silent = TRUE), add = TRUE)
  breaker_reset()
  cache_reset()

  res <- get_json(proc$url(), path = "flaky", source = "Flaky", timeout = 10)

  expect_true(res$ok)
  expect_equal(res$http, 200)
  expect_false(is.null(res$data$attempts))
})
