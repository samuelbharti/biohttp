test_that("a host with no recorded pause waits for nothing", {
  ratelimit_reset()
  waited <- ratelimit_wait("host.test", sleep = function(s) {
    stop("should not sleep")
  })
  expect_identical(waited, 0)
})

test_that("recording a pause makes the next wait sleep for it", {
  ratelimit_reset()
  ratelimit_record("host.test", retry_after = 5, now = 1000)

  slept <- numeric()
  waited <- ratelimit_wait(
    "host.test",
    now = 1000,
    sleep = function(s) slept <<- c(slept, s)
  )

  expect_equal(waited, 5)
  expect_equal(slept, 5)
  ratelimit_reset()
})

test_that("a NULL or NA retry_after falls back to the default pause", {
  ratelimit_reset()
  withr::local_envvar(BIOHTTP_RATELIMIT_DEFAULT_PAUSE = "7")

  ratelimit_record("a.test", retry_after = NULL, now = 1000)
  ratelimit_record("b.test", retry_after = NA_real_, now = 1000)

  expect_equal(
    ratelimit_wait("a.test", now = 1000, sleep = function(s) NULL),
    7
  )
  expect_equal(
    ratelimit_wait("b.test", now = 1000, sleep = function(s) NULL),
    7
  )
  ratelimit_reset()
})

test_that("a later, shorter pause does not shorten an existing one", {
  # Of several retryable responses in one batch, the longest asked-for wait
  # wins: a second record() call for the same host must never move
  # pause_until earlier.
  ratelimit_reset()
  ratelimit_record("host.test", retry_after = 30, now = 1000)
  ratelimit_record("host.test", retry_after = 2, now = 1000)

  waited <- ratelimit_wait("host.test", now = 1000, sleep = function(s) NULL)
  expect_equal(waited, 30)
  ratelimit_reset()
})

test_that("an elapsed pause waits for nothing", {
  ratelimit_reset()
  ratelimit_record("host.test", retry_after = 5, now = 1000)

  waited <- ratelimit_wait(
    "host.test",
    now = 1010,
    sleep = function(s) stop("should not sleep")
  )
  expect_identical(waited, 0)
  ratelimit_reset()
})

test_that("ratelimit_reset clears every host", {
  ratelimit_record("a.test", retry_after = 5, now = 1000)
  ratelimit_record("b.test", retry_after = 5, now = 1000)
  ratelimit_reset()

  expect_identical(
    ratelimit_wait("a.test", now = 1000, sleep = function(s) stop("no")),
    0
  )
  expect_identical(
    ratelimit_wait("b.test", now = 1000, sleep = function(s) stop("no")),
    0
  )
})

test_that("a pause past the ceiling is probed once it has held that long", {
  breaker_reset()
  ratelimit_reset()
  ratelimit_record("rl.test", retry_after = 86400)
  calls <- 0L
  up <- FALSE
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    if (!up) {
      return(httr2::response(
        status_code = 503,
        headers = list(`Retry-After` = "86400")
      ))
    }
    httr2::response(
      status_code = 200,
      headers = list(`content-type` = "application/json"),
      body = charToRaw("{}")
    )
  })
  req <- req_defaults(httr2::request("https://rl.test/x"), max_tries = 1)

  # Inside the first minute nothing goes out.
  expect_identical(perform(req, "S")$status, "rate_limited")
  expect_identical(calls, 0L)

  # A minute on, one call goes out. The host still asks for a day.
  ratelimit_since[["rl.test"]] <- ratelimit_since[["rl.test"]] - 61
  expect_identical(perform(req, "S")$http, 503L)
  expect_identical(calls, 1L)
  expect_identical(perform(req, "S")$status, "rate_limited")
  expect_identical(calls, 1L)

  # Another minute on, the probe gets an answer, and the pause is gone.
  up <- TRUE
  ratelimit_since[["rl.test"]] <- ratelimit_since[["rl.test"]] - 61
  expect_identical(perform(req, "S")$status, "ok")
  expect_identical(ratelimit_remaining("rl.test"), 0)
  ratelimit_reset()
})

test_that("a batch probes a long pause the same way", {
  breaker_reset()
  ratelimit_reset()
  ratelimit_record("rl.test", retry_after = 86400)
  ratelimit_since[["rl.test"]] <- ratelimit_since[["rl.test"]] - 61
  httr2::local_mocked_responses(function(req) {
    httr2::response(
      status_code = 200,
      headers = list(`content-type` = "application/json"),
      body = charToRaw("{}")
    )
  })
  reqs <- lapply(
    c("https://rl.test/a", "https://rl.test/b"),
    function(url) req_defaults(httr2::request(url))
  )

  res <- perform_many(reqs, "S")

  expect_identical(
    vapply(res, function(r) r$status, character(1)),
    c("ok", "ok")
  )
  expect_identical(ratelimit_remaining("rl.test"), 0)
  ratelimit_reset()
})
