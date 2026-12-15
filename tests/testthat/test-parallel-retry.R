# The batched retry pass added in parallel.R: a 429 or a 503 gets one more
# chance, honoring Retry-After between passes; a settled answer (ok, no_data,
# any other 4xx) never does. `sleep` is injectable everywhere here so these
# tests assert what would have been waited for without actually waiting,
# except the one true end-to-end test at the bottom, which uses a real but
# tiny wait to prove the public API path works with nothing mocked out.

ok_response <- function() {
  httr2::response(
    status_code = 200,
    headers = list(`content-type` = "application/json"),
    body = charToRaw('{"ok":true}')
  )
}

test_that("a 429 with Retry-After is retried once, waiting the header value", {
  breaker_reset()
  ratelimit_reset()
  attempts <- 0L
  httr2::local_mocked_responses(function(req) {
    attempts <<- attempts + 1L
    if (attempts == 1L) {
      return(httr2::response(
        status_code = 429,
        headers = list(`Retry-After` = "5")
      ))
    }
    ok_response()
  })
  reqs <- list(req_defaults(httr2::request("https://mock.test/x")))
  slept <- numeric()

  res <- perform_many_with(
    reqs,
    "S",
    max_active = 6,
    progress = FALSE,
    read_body = read_json_body,
    max_tries = 3,
    sleep = function(s) slept <<- c(slept, s)
  )

  expect_identical(attempts, 2L)
  expect_identical(res[[1]]$status, "ok")
  # Recording and waiting each stamp their own Sys.time(), so the actual
  # wait is the header value minus the microseconds already spent between
  # the two calls, not exactly 5.
  expect_equal(slept, 5, tolerance = 0.01)
  ratelimit_reset()
})

test_that("a persistent 503 is capped at max_tries, not retried forever", {
  breaker_reset()
  ratelimit_reset()
  calls <- 0L
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    httr2::response(status_code = 503)
  })
  reqs <- list(req_defaults(httr2::request("https://mock.test/x")))

  res <- perform_many_with(
    reqs,
    "S",
    max_active = 6,
    progress = FALSE,
    read_body = read_json_body,
    max_tries = 3,
    base_pause = 0,
    sleep = function(s) NULL
  )

  expect_identical(calls, 3L)
  expect_identical(res[[1]]$status, "error")
  ratelimit_reset()
})

test_that("a dropped connection is retried in a batch, as in one call", {
  breaker_reset()
  ratelimit_reset()
  calls <- 0L
  # A mocked response cannot fail at the transport level, so the batch
  # dispatcher itself is replaced: the first pass gets no response at all.
  testthat::local_mocked_bindings(
    req_perform_parallel = function(reqs, ...) {
      calls <<- calls + 1L
      lapply(reqs, function(req) {
        if (calls == 1L) {
          simpleError("Connection reset by peer")
        } else {
          ok_response()
        }
      })
    },
    .package = "httr2"
  )
  reqs <- list(req_defaults(httr2::request("https://mock.test/x")))

  res <- perform_many_with(
    reqs,
    "S",
    max_active = 6,
    progress = FALSE,
    read_body = read_json_body,
    max_tries = 3,
    base_pause = 0,
    sleep = function(s) NULL
  )

  expect_identical(calls, 2L)
  expect_identical(res[[1]]$status, "ok")
  ratelimit_reset()
})

test_that("a breaker opened by one pass keeps that pass's results (#63)", {
  breaker_reset()
  ratelimit_reset()
  calls <- 0L
  testthat::local_mocked_bindings(
    req_perform_parallel = function(reqs, ...) {
      calls <<- calls + 1L
      lapply(reqs, function(req) simpleError("Timeout was reached"))
    },
    .package = "httr2"
  )
  # One timeout per request, enough of them to open the breaker in one pass.
  urls <- paste0("https://mock.test/", seq_len(breaker_threshold()))
  reqs <- lapply(urls, function(url) req_defaults(httr2::request(url)))

  res <- perform_many_with(
    reqs,
    "S",
    max_active = 6,
    progress = FALSE,
    read_body = read_json_body,
    max_tries = 3,
    base_pause = 0,
    sleep = function(s) NULL
  )

  expect_identical(calls, 1L)
  expect_true(breaker_open("mock.test"))
  expect_identical(
    unique(vapply(res, function(r) r$status, character(1))),
    "timeout"
  )
  breaker_reset()
  ratelimit_reset()
})

test_that("a 429 on the last pass still records a pause (#57)", {
  breaker_reset()
  ratelimit_reset()
  httr2::local_mocked_responses(function(req) {
    httr2::response(status_code = 429, headers = list(`Retry-After` = "60"))
  })
  reqs <- list(req_defaults(httr2::request("https://rl.test/a")))

  res <- perform_many(reqs, "S", max_tries = 1)

  expect_identical(res[[1]]$status, "rate_limited")
  waited <- NULL
  ratelimit_wait("rl.test", sleep = function(s) waited <<- s)
  expect_equal(waited, 60, tolerance = 0.5)
  ratelimit_reset()
})

test_that("a 503 with no Retry-After on the last pass records the default", {
  breaker_reset()
  ratelimit_reset()
  withr::local_envvar(BIOHTTP_RATELIMIT_DEFAULT_PAUSE = "7")
  httr2::local_mocked_responses(function(req) {
    httr2::response(status_code = 503)
  })
  reqs <- list(req_defaults(httr2::request("https://rl.test/a")))

  perform_many(reqs, "S", max_tries = 1)

  waited <- NULL
  ratelimit_wait("rl.test", sleep = function(s) waited <<- s)
  expect_equal(waited, 7, tolerance = 0.5)
  ratelimit_reset()
})

test_that("a 500 on the last pass records no pause", {
  breaker_reset()
  ratelimit_reset()
  httr2::local_mocked_responses(function(req) {
    httr2::response(status_code = 500)
  })
  reqs <- list(req_defaults(httr2::request("https://rl.test/a")))

  perform_many(reqs, "S", max_tries = 1)

  expect_identical(ratelimit_wait("rl.test", sleep = function(s) NULL), 0)
})

test_that("a Retry-After past the ceiling ends the batch at once (#58)", {
  breaker_reset()
  ratelimit_reset()
  calls <- 0L
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    httr2::response(status_code = 429, headers = list(`Retry-After` = "3600"))
  })
  reqs <- list(req_defaults(httr2::request("https://rl.test/a")))

  res <- perform_many_with(
    reqs,
    "S",
    max_active = 6,
    progress = FALSE,
    read_body = read_json_body,
    max_tries = 3,
    sleep = function(s) stop("a wait past the ceiling is never slept")
  )

  expect_identical(calls, 1L)
  expect_identical(res[[1]]$status, "rate_limited")
  expect_equal(res[[1]]$retry_after, 3600)
  ratelimit_reset()
})

test_that("a batch to a host paused past the ceiling sends nothing (#58)", {
  breaker_reset()
  ratelimit_reset()
  ratelimit_record("rl.test", retry_after = 600)
  httr2::local_mocked_responses(function(req) stop("nothing may be sent"))
  reqs <- lapply(
    c("https://rl.test/a", "https://rl.test/b"),
    function(url) req_defaults(httr2::request(url))
  )

  res <- perform_many(reqs, "S")

  expect_identical(
    vapply(res, function(r) r$status, character(1)),
    c("rate_limited", "rate_limited")
  )
  expect_true(is.na(res[[1]]$http))
  expect_equal(res[[1]]$retry_after, 600, tolerance = 1)
  expect_match(res[[1]]$detail, "BIOHTTP_RATELIMIT_MAX_PAUSE", fixed = TRUE)
  ratelimit_reset()
})

test_that("the ceiling follows BIOHTTP_RATELIMIT_MAX_PAUSE", {
  breaker_reset()
  ratelimit_reset()
  withr::local_envvar(BIOHTTP_RATELIMIT_MAX_PAUSE = "1000")
  ratelimit_record("rl.test", retry_after = 600)
  httr2::local_mocked_responses(function(req) ok_response())
  reqs <- list(req_defaults(httr2::request("https://rl.test/a")))
  slept <- NULL

  res <- perform_many_with(
    reqs,
    "S",
    max_active = 6,
    progress = FALSE,
    read_body = read_json_body,
    sleep = function(s) slept <<- s
  )

  expect_identical(res[[1]]$status, "ok")
  expect_equal(slept, 600, tolerance = 1)
  ratelimit_reset()
})

test_that("a 404 is a settled answer and is never retried", {
  breaker_reset()
  calls <- 0L
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    httr2::response(status_code = 404)
  })
  reqs <- list(req_defaults(httr2::request("https://mock.test/x")))

  res <- perform_many_with(
    reqs,
    "S",
    max_active = 6,
    progress = FALSE,
    read_body = read_json_body,
    max_tries = 3,
    sleep = function(s) stop("a settled answer must not wait for anything")
  )

  expect_identical(calls, 1L)
  expect_identical(res[[1]]$status, "no_data")
})

test_that("repeated 429s across retry passes never trip the breaker", {
  # A 429 proves the host is reachable, so breaker.R clears the count for it
  # on every one of them. That rule does not change here: pacing a
  # rate-limited host is ratelimit.R's job, not a reason to take it out of
  # rotation.
  breaker_reset()
  ratelimit_reset()
  httr2::local_mocked_responses(function(req) {
    httr2::response(status_code = 429, headers = list(`Retry-After` = "0.01"))
  })
  reqs <- list(req_defaults(httr2::request("https://mock.test/x")))

  res <- perform_many_with(
    reqs,
    "S",
    max_active = 6,
    progress = FALSE,
    read_body = read_json_body,
    max_tries = breaker_threshold() + 2L,
    sleep = function(s) NULL
  )

  expect_identical(res[[1]]$status, "rate_limited")
  expect_false(breaker_open("mock.test"))
  ratelimit_reset()
})

test_that("only the failed entries are redispatched, not the whole batch", {
  breaker_reset()
  ratelimit_reset()
  # We keep this in an environment instead of using `<<-`. lintr flags `<<-`,
  # and it grabs whatever binding it happens to find up the stack. `tries`
  # below already works this way.
  record <- new.env()
  record$seen <- character()
  tries <- new.env()
  httr2::local_mocked_responses(function(req) {
    path <- req$url
    record$seen <- c(record$seen, path)
    n <- (tries[[path]] %||% 0L) + 1L
    tries[[path]] <- n
    if (grepl("bad", path, fixed = TRUE) && n == 1L) {
      return(httr2::response(status_code = 503))
    }
    ok_response()
  })
  reqs <- list(
    req_defaults(httr2::request("https://mock.test/good1")),
    req_defaults(httr2::request("https://mock.test/bad")),
    req_defaults(httr2::request("https://mock.test/good2"))
  )

  res <- perform_many_with(
    reqs,
    "S",
    max_active = 6,
    progress = FALSE,
    read_body = read_json_body,
    max_tries = 2,
    base_pause = 0,
    sleep = function(s) NULL
  )

  expect_true(all(vapply(res, function(r) r$status, character(1)) == "ok"))
  expect_identical(sum(grepl("good1", record$seen, fixed = TRUE)), 1L)
  expect_identical(sum(grepl("good2", record$seen, fixed = TRUE)), 1L)
  expect_identical(sum(grepl("bad", record$seen, fixed = TRUE)), 2L)
  ratelimit_reset()
})

test_that("transport_stats shows a bounded retry tail, not runaway dispatch", {
  breaker_reset()
  ratelimit_reset()
  transport_stats_reset()
  httr2::local_mocked_responses(function(req) {
    httr2::response(status_code = 503)
  })
  reqs <- lapply(1:5, function(i) {
    req_defaults(httr2::request(paste0("https://mock.test/", i)))
  })

  perform_many_with(
    reqs,
    "S",
    max_active = 6,
    progress = FALSE,
    read_body = read_json_body,
    max_tries = 3,
    base_pause = 0,
    sleep = function(s) NULL
  )

  st <- transport_stats()
  expect_identical(st$dispatched, 15L)
  expect_identical(st$retried, 10L)
  transport_stats_reset()
  ratelimit_reset()
})

test_that("max_tries = 1 disables the retry pass entirely", {
  breaker_reset()
  calls <- 0L
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    httr2::response(status_code = 503)
  })
  reqs <- list(req_defaults(httr2::request("https://mock.test/x")))

  res <- perform_many_with(
    reqs,
    "S",
    max_active = 6,
    progress = FALSE,
    read_body = read_json_body,
    max_tries = 1,
    sleep = function(s) stop("must not wait when retry is disabled")
  )

  expect_identical(calls, 1L)
  expect_identical(res[[1]]$status, "error")
})

test_that("get_json_many retries a 503 chunk through the public batch API", {
  breaker_reset()
  ratelimit_reset()
  cache_reset()
  calls <- 0L
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    if (calls < 2L) {
      return(httr2::response(status_code = 503))
    }
    ok_response()
  })

  res <- get_json_many(
    "https://mock.test",
    "query",
    list(list(q = "A")),
    source = "S",
    max_tries = 3
  )

  expect_identical(res[[1]]$status, "ok")
  expect_identical(calls, 2L)
  ratelimit_reset()
  cache_reset()
})

test_that("get_text_many retries a 503 the same way get_json_many does", {
  # get_text_many was written on a branch that predates the retry work, so when
  # the two were merged it was the one batch wrapper not passing max_tries
  # down. Nothing caught that, because every other retry test goes through
  # get_json_many or perform_many_with. This one keeps the text path honest.
  breaker_reset()
  ratelimit_reset()
  cache_reset()
  calls <- 0L
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    if (calls < 2L) {
      return(httr2::response(status_code = 503))
    }
    httr2::response(
      status_code = 200,
      headers = list(`content-type` = "text/plain"),
      body = charToRaw(
        "gene	score
"
      )
    )
  })

  res <- get_text_many(
    "https://mock.test",
    "download",
    list(list()),
    source = "S",
    max_tries = 3
  )

  expect_identical(res[[1]]$status, "ok")
  expect_identical(calls, 2L)
  ratelimit_reset()
  cache_reset()
})

test_that("perform_many honors max_tries end to end, with a real tiny wait", {
  # No injected sleep here: this is the one test proving the public API
  # path (perform_many -> perform_many_with -> ratelimit_wait -> Sys.sleep)
  # works with nothing mocked out. Retry-After is set to 50ms so the real
  # wait costs the suite almost nothing.
  breaker_reset()
  ratelimit_reset()
  calls <- 0L
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    if (calls < 2L) {
      return(httr2::response(
        status_code = 429,
        headers = list(`Retry-After` = "0.05")
      ))
    }
    ok_response()
  })
  reqs <- list(req_defaults(httr2::request("https://mock.test/x")))

  res <- perform_many(reqs, "S", max_tries = 3)

  expect_identical(res[[1]]$status, "ok")
  expect_identical(calls, 2L)
  ratelimit_reset()
})

test_that("a batch does not retry a reply curl refused", {
  breaker_reset()
  ratelimit_reset()
  calls <- 0L
  testthat::local_mocked_bindings(
    req_perform_parallel = function(reqs, ...) {
      calls <<- calls + 1L
      lapply(reqs, function(req) {
        rlang::error_cnd(
          "httr2_failure",
          message = "Failed to perform HTTP request.",
          parent = rlang::error_cnd(
            "curl_error_http2_stream",
            message = "Stream error in the HTTP/2 framing layer"
          )
        )
      })
    },
    .package = "httr2"
  )
  reqs <- list(req_defaults(httr2::request("https://mock.test/x")))

  res <- perform_many_with(
    reqs,
    "S",
    max_active = 6,
    progress = FALSE,
    read_body = read_json_body,
    max_tries = 3,
    sleep = function(s) stop("a reply curl refused is not retried")
  )

  expect_identical(calls, 1L)
  expect_identical(res[[1]]$status, "error")
  ratelimit_reset()
})
