json_response <- function(body, status = 200L) {
  httr2::response(
    status_code = status,
    headers = list(`content-type` = "application/json"),
    body = charToRaw(body)
  )
}

test_that("perform returns ok with the parsed body on a 2xx", {
  breaker_reset()
  httr2::local_mocked_responses(list(json_response('{"a":1,"b":[2,3]}')))
  res <- perform(req_defaults(httr2::request("https://mock.test/x")), "S")

  expect_true(res$ok)
  expect_identical(res$status, "ok")
  expect_equal(res$http, 200)
  expect_equal(res$data$a, 1)
  expect_identical(res$source, "S")
})

test_that("perform classifies non-2xx responses onto the enum", {
  breaker_reset()
  req <- req_defaults(httr2::request("https://mock.test/x"))

  httr2::local_mocked_responses(list(httr2::response(status_code = 404)))
  expect_identical(perform(req, "S")$status, "no_data")

  httr2::local_mocked_responses(list(httr2::response(status_code = 429)))
  expect_identical(perform(req, "S")$status, "rate_limited")

  httr2::local_mocked_responses(list(httr2::response(status_code = 503)))
  expect_identical(perform(req, "S")$status, "error")
})

test_that("a 2xx with no body is no_data, from both readers", {
  breaker_reset()
  req <- req_defaults(httr2::request("https://mock.test/x"))

  httr2::local_mocked_responses(list(httr2::response(status_code = 204)))
  res <- perform(req, "S")
  expect_identical(res$status, "no_data")
  expect_identical(res$http, 204L)
  expect_match(res$detail, "HTTP 204 with no body", fixed = TRUE)

  httr2::local_mocked_responses(list(httr2::response(status_code = 200)))
  res <- perform_text(req, "S")
  expect_identical(res$status, "no_data")
  expect_identical(res$http, 200L)
  # The host answered, so the breaker stays closed.
  expect_false(breaker_open("mock.test"))
})

test_that("a single call to a host paused past the ceiling sends nothing", {
  breaker_reset()
  ratelimit_reset()
  ratelimit_record("mock.test", retry_after = 600)
  httr2::local_mocked_responses(function(req) stop("nothing may be sent"))

  res <- perform(req_defaults(httr2::request("https://mock.test/x")), "S")

  expect_identical(res$status, "rate_limited")
  expect_true(is.na(res$http))
  expect_equal(res$retry_after, 600, tolerance = 1)
  ratelimit_reset()
})

test_that("a 429 in a single call records a pause the next call waits out", {
  breaker_reset()
  ratelimit_reset()
  httr2::local_mocked_responses(function(req) {
    httr2::response(status_code = 429, headers = list(`Retry-After` = "30"))
  })
  req <- req_defaults(httr2::request("https://mock.test/x"), max_tries = 1)

  expect_identical(perform(req, "S")$status, "rate_limited")
  expect_equal(ratelimit_remaining("mock.test"), 30, tolerance = 1)

  waited <- NULL
  local_mocked_bindings(ratelimit_wait = function(host, ...) {
    waited <<- ratelimit_remaining(host)
    invisible(0)
  })
  perform(req, "S")
  expect_equal(waited, 30, tolerance = 1)
  ratelimit_reset()
})

test_that("a 500 in a single call records no pause", {
  breaker_reset()
  ratelimit_reset()
  httr2::local_mocked_responses(list(httr2::response(status_code = 500)))
  req <- req_defaults(httr2::request("https://mock.test/x"), max_tries = 1)

  perform(req, "S")

  expect_identical(ratelimit_remaining("mock.test"), 0)
})

test_that("a query value with several elements is sent comma-separated (#61)", {
  req <- build_get(
    "https://mock.test",
    "q",
    list(fields = c("symbol", "name", NA), q = "BRCA1", empty = c(NA, ""))
  )
  expect_identical(
    req$url,
    "https://mock.test/q?fields=symbol,name&q=BRCA1"
  )

  breaker_reset()
  cache_reset()
  httr2::local_mocked_responses(function(req) {
    json_response(paste0('{"url":"', req$url, '"}'))
  })
  res <- get_json(
    "https://mock.test",
    path = "q",
    query = list(fields = c("symbol", "name")),
    source = "S"
  )
  expect_identical(res$status, "ok")
  expect_identical(res$data$url, "https://mock.test/q?fields=symbol,name")
  cache_reset()
})

test_that("a 4xx or 5xx keeps what the service said in detail (#52)", {
  breaker_reset()
  req <- req_defaults(httr2::request("https://mock.test/x"), max_tries = 1)
  detail_for <- function(resp) {
    httr2::local_mocked_responses(list(resp))
    res <- perform(req, "S")
    # The sentence a user reads does not change.
    expect_identical(res$error, http_error_message("S", http = res$http))
    res$detail
  }

  expect_identical(
    detail_for(json_response('{"message":"Invalid organism: Hsapiens"}', 400L)),
    "S returned HTTP 400: Invalid organism: Hsapiens"
  )
  expect_identical(
    detail_for(json_response('{"error":"No valid lookup found"}', 400L)),
    "S returned HTTP 400: No valid lookup found"
  )
  expect_identical(
    detail_for(httr2::response(
      status_code = 400,
      body = charToRaw("Error parsing query:\n  missing ')' at '<EOF>'")
    )),
    "S returned HTTP 400: Error parsing query: missing ')' at '<EOF>'"
  )
  expect_identical(
    detail_for(httr2::response(
      status_code = 502,
      headers = list(`content-type` = "text/html"),
      body = charToRaw(paste0(
        "<html><head><style>body {}</style><title>502 Bad Gateway</title>",
        "</head><body><h1>Bad Gateway</h1></body></html>"
      ))
    )),
    "S returned HTTP 502: 502 Bad Gateway Bad Gateway"
  )
  expect_identical(
    detail_for(httr2::response(status_code = 404)),
    "S returned HTTP 404"
  )

  long <- detail_for(httr2::response(
    status_code = 500,
    body = charToRaw(strrep("a", 1000))
  ))
  expect_identical(nchar(long), nchar("S returned HTTP 500: ") + 300L + 3L)
})

test_that("an error body that echoes a credential is redacted (#52)", {
  breaker_reset()
  httr2::local_mocked_responses(list(json_response(
    '{"message":"Bad request: /x?api_key=SECRET123456"}',
    400L
  )))
  res <- perform(
    req_defaults(httr2::request("https://mock.test/x"), max_tries = 1),
    "S",
    secret_query = list(api_key = "SECRET123456")
  )
  expect_no_match(res$detail, "SECRET123456", fixed = TRUE)
  expect_match(res$detail, "api_key=<redacted>", fixed = TRUE)
})

test_that("perform never throws on a transport failure", {
  breaker_reset()
  testthat::local_mocked_bindings(
    req_perform = function(req, ...) stop("Could not resolve host: mock.test"),
    .package = "httr2"
  )
  res <- perform(req_defaults(httr2::request("https://mock.test/x")), "S")

  expect_false(res$ok)
  expect_identical(res$status, "error")
  expect_true(is.na(res$http))
  expect_match(res$detail, "Could not reach S", fixed = TRUE)
  breaker_reset()
})

test_that("a transport timeout classifies as timeout, not a generic error", {
  breaker_reset()
  testthat::local_mocked_bindings(
    req_perform = function(req, ...) stop("Timeout was reached after 20000 ms"),
    .package = "httr2"
  )
  res <- perform(req_defaults(httr2::request("https://mock.test/x")), "S")
  expect_identical(res$status, "timeout")
  breaker_reset()
})

# --- The three failure classes, and which of them touches the breaker --------
# This is the rule the four app-local layers disagreed about, so each class gets
# its own assertion about the breaker rather than one combined test.

test_that("only a transport failure counts against the breaker", {
  breaker_reset()
  testthat::local_mocked_bindings(
    req_perform = function(req, ...) stop("Could not resolve host: mock.test"),
    .package = "httr2"
  )
  req <- req_defaults(httr2::request("https://mock.test/x"))
  for (i in seq_len(breaker_threshold())) {
    perform(req, "S")
  }
  expect_true(breaker_open("mock.test"))
  breaker_reset()
})

test_that("a non-2xx does not count against the breaker", {
  breaker_reset()
  req <- req_defaults(httr2::request("https://mock.test/x"))
  # A 503 means the host answered. It is unhealthy, not unreachable, and taking
  # it out of rotation for that would turn a partial outage into a total one.
  httr2::local_mocked_responses(function(req) {
    httr2::response(status_code = 503)
  })
  for (i in seq_len(breaker_threshold() + 1L)) {
    expect_identical(perform(req, "S")$status, "error")
  }
  expect_false(breaker_open("mock.test"))
  breaker_reset()
})

test_that("a 2xx with an unreadable body is a data error, not a bad host", {
  breaker_reset()
  req <- req_defaults(httr2::request("https://mock.test/x"))
  # A 200 whose body is not JSON: an HTML maintenance page, a proxy
  # interstitial. The host answered, so this classifies as a data error
  # carrying the real code, and it must never count against the host, even
  # repeated past the breaker threshold.
  httr2::local_mocked_responses(function(req) {
    json_response("<html>maintenance</html>")
  })
  for (i in seq_len(breaker_threshold() + 1L)) {
    res <- perform(req, "S")
    expect_identical(res$status, "error")
    expect_equal(res$http, 200)
    expect_match(res$detail, "unreadable body")
  }
  expect_false(breaker_open("mock.test"))
  breaker_reset()
})

test_that("perform short-circuits to skipped when the breaker is open", {
  breaker_reset()
  for (i in seq_len(breaker_threshold())) {
    breaker_record("mock.test", reachable = FALSE)
  }
  # No mock is installed, so a real request would go out. skipped proves none
  # did.
  res <- perform(req_defaults(httr2::request("https://mock.test/x")), "S")
  expect_identical(res$status, "skipped")
  expect_match(res$detail, "breaker open")
  breaker_reset()
})

# --- The text variant --------------------------------------------------------

test_that("perform_text returns the body verbatim in data", {
  breaker_reset()
  body <- "gene\tclassification\nBRCA1\tDefinitive\n"
  httr2::local_mocked_responses(list(httr2::response(
    status_code = 200,
    body = charToRaw(body)
  )))
  res <- perform_text(
    req_defaults(httr2::request("https://mock.test/f.tsv")),
    "ClinGen"
  )

  expect_true(res$ok)
  expect_identical(res$data, body)
})

test_that("perform_text uses the same envelope and the same breaker rule", {
  breaker_reset()
  req <- req_defaults(httr2::request("https://mock.test/f.tsv"))
  httr2::local_mocked_responses(function(req) {
    httr2::response(status_code = 500)
  })
  for (i in seq_len(breaker_threshold() + 1L)) {
    expect_identical(perform_text(req, "ClinGen")$status, "error")
  }
  expect_false(breaker_open("mock.test"))
  breaker_reset()
})

# --- The convenience wrappers ------------------------------------------------

test_that("get_json drops blank query values rather than sending param=", {
  breaker_reset()
  cache_reset()
  seen <- NULL
  httr2::local_mocked_responses(function(req) {
    seen <<- req$url
    json_response('{"ok":true}')
  })
  get_json(
    "https://mock.test",
    path = "query",
    query = list(q = "BRCA1", species = NULL, build = "", fields = NA),
    source = "S"
  )

  expect_match(seen, "q=BRCA1", fixed = TRUE)
  expect_false(grepl("species", seen, fixed = TRUE))
  expect_false(grepl("build", seen, fixed = TRUE))
  expect_false(grepl("fields", seen, fixed = TRUE))
})

test_that("post_json keys the cache on the body, not just the url", {
  breaker_reset()
  cache_reset()
  calls <- 0L
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    json_response('{"ok":true}')
  })
  url <- "https://mock.test/graphql"
  post_json(url, body = list(query = "one"), source = "S")
  post_json(url, body = list(query = "two"), source = "S")
  post_json(url, body = list(query = "one"), source = "S")

  # Two distinct bodies, so two calls; the third repeats the first and is
  # served from the cache.
  expect_identical(calls, 2L)
})

test_that("two callers with different credentials do not share a cache entry", {
  # Keying on the url alone would serve one caller's response to another, which
  # for a key-gated source is somebody else's data.
  breaker_reset()
  cache_reset()
  bodies <- c('{"who":"alice"}', '{"who":"bob"}')
  calls <- 0L
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    json_response(bodies[min(calls, length(bodies))])
  })

  alice <- get_json(
    "https://mock.test",
    path = "me",
    source = "S",
    headers = list(Authorization = "Bearer alice-token")
  )
  bob <- get_json(
    "https://mock.test",
    path = "me",
    source = "S",
    headers = list(Authorization = "Bearer bob-token")
  )

  expect_identical(calls, 2L)
  expect_identical(alice$data$who, "alice")
  expect_identical(bob$data$who, "bob")
})

test_that("the same credentials still hit the cache", {
  breaker_reset()
  cache_reset()
  calls <- 0L
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    json_response('{"ok":true}')
  })
  hdrs <- list(Authorization = "Bearer same-token")

  get_json("https://mock.test", path = "me", source = "S", headers = hdrs)
  get_json("https://mock.test", path = "me", source = "S", headers = hdrs)

  expect_identical(calls, 1L)
})

test_that("perform and perform_text share one core", {
  # They differ only in how a 2xx body is read, so the breaker rule and the
  # three failure classes cannot drift apart between them. Two near-identical
  # copies is exactly how the four app-local layers diverged.
  expect_true(is.function(perform_with))
  expect_identical(
    names(formals(perform_with)),
    c("req", "source", "read_body", "secret_query", "sleep")
  )
})

test_that("get_text returns a string and caches it once per url", {
  breaker_reset()
  cache_reset()
  calls <- 0L
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    httr2::response(status_code = 200, body = charToRaw("a\tb\n"))
  })
  first <- get_text("https://mock.test", path = "f.tsv", source = "S")
  second <- get_text("https://mock.test", path = "f.tsv", source = "S")

  expect_identical(first$data, "a\tb\n")
  expect_identical(second$data, "a\tb\n")
  expect_identical(calls, 1L)
})

test_that("post_form sends a form and caches on the url and the fields", {
  breaker_reset()
  cache_reset()
  seen <- list()
  httr2::local_mocked_responses(function(req) {
    seen[[length(seen) + 1L]] <<- req$body
    json_response('{"result":{"uids":["672","7157"]}}')
  })
  url <- "https://mock.test/esummary.fcgi"

  res <- post_form(
    url,
    body = list(db = "gene", id = c("672", "7157"), term = NA),
    source = "NCBI"
  )
  expect_identical(res$status, "ok")
  expect_identical(seen[[1]]$type, "form")
  expect_identical(
    lapply(seen[[1]]$data, as.character),
    list(db = "gene", id = "672,7157")
  )

  # Same fields: served from cache. Other fields: a new request.
  post_form(
    url,
    body = list(db = "gene", id = c("672", "7157")),
    source = "NCBI"
  )
  expect_length(seen, 1L)
  post_form(url, body = list(db = "gene", id = "1956"), source = "NCBI")
  expect_length(seen, 2L)

  # A JSON body with the same fields is a different request.
  post_json(url, body = list(db = "gene", id = "1956"), source = "NCBI")
  expect_length(seen, 3L)
  cache_reset()
})

test_that("post_form_many shares entries with post_form", {
  breaker_reset()
  cache_reset()
  calls <- 0L
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    json_response(paste0('{"id":"', req$body$data$id, '"}'))
  })
  url <- "https://mock.test/esummary.fcgi"

  post_form(url, body = list(db = "gene", id = "672"), source = "NCBI")
  res <- post_form_many(
    url,
    bodies = list(
      list(db = "gene", id = "672"),
      list(db = "gene", id = "7157")
    ),
    source = "NCBI"
  )
  expect_identical(calls, 2L)
  expect_identical(
    vapply(res, function(r) r$data$id, character(1)),
    c("672", "7157")
  )
  cache_reset()
})

test_that("an error body that echoes a header token is redacted", {
  breaker_reset()
  ratelimit_reset()
  httr2::local_mocked_responses(function(req) {
    json_response('{"message":"Invalid API key: dummy-token-for-tests"}', 401L)
  })
  req <- req_defaults(
    httr2::request("https://mock.test/x"),
    max_tries = 1,
    headers = list(`x-api-key` = "dummy-token-for-tests")
  )

  res <- perform(req, "S")
  expect_identical(
    res$detail,
    "S returned HTTP 401: Invalid API key: <redacted>"
  )

  many <- perform_many(list(req), "S", max_tries = 1)
  expect_identical(many[[1]]$detail, res$detail)

  # The token alone, echoed without its scheme.
  bearer <- req_defaults(
    httr2::request("https://mock.test/x"),
    max_tries = 1,
    headers = list(Authorization = "Bearer dummy-token-for-tests")
  )
  expect_no_match(
    perform(bearer, "S")$detail,
    "dummy-token-for-tests",
    fixed = TRUE
  )
})

test_that("a dropped connection is retried in a single call, an unknown host is not", {
  breaker_reset()
  ratelimit_reset()
  transport_stats_reset()
  calls <- 0L
  failure <- NULL
  testthat::local_mocked_bindings(
    req_perform = function(req, ...) {
      calls <<- calls + 1L
      if (calls == 1L || !is.null(failure)) {
        rlang::abort(
          "Failed to perform HTTP request.",
          class = c("httr2_failure", "httr2_error"),
          parent = failure %||%
            rlang::error_cnd(
              "curl_error_recv_error",
              message = "Connection reset by peer"
            )
        )
      }
      json_response('{"ok":true}')
    },
    .package = "httr2"
  )
  req <- req_defaults(httr2::request("https://mock.test/x"), max_tries = 3)
  slept <- numeric()

  res <- perform_with(
    req,
    "S",
    read_json_body,
    sleep = function(s) slept <<- c(slept, s)
  )
  expect_identical(res$status, "ok")
  expect_identical(calls, 2L)
  expect_length(slept, 1L)
  expect_identical(transport_stats()$dispatched, 2L)

  calls <- 0L
  failure <- rlang::error_cnd(
    "curl_error_couldnt_resolve_host",
    message = "Could not resolve host: mock.test"
  )
  res <- perform_with(
    req,
    "S",
    read_json_body,
    sleep = function(s) stop("an unknown host is not retried")
  )
  expect_identical(res$status, "error")
  expect_identical(calls, 1L)
  transport_stats_reset()
  breaker_reset()
})
