test_that("http_error_message says something actionable per failure class", {
  expect_match(http_error_message("S", http = 404L), "No S data was found")
  expect_match(http_error_message("S", http = 429L), "busy")
  expect_match(http_error_message("S", http = 503L), "temporarily unavailable")
  expect_match(http_error_message("S", http = 418L), "Could not retrieve")

  expect_match(
    http_error_message("S", condition = simpleError("Timeout was reached")),
    "took too long"
  )
  expect_match(
    http_error_message("S", condition = simpleError("Could not resolve host")),
    "Check your connection"
  )
  expect_match(
    http_error_message("S", condition = simpleError("something odd")),
    "temporarily unavailable"
  )
})

test_that("http_error_message always returns a sentence, even for a 2xx", {
  # A 2xx gets here when the response arrived and was unusable anyway: a 200
  # carrying an HTML error page, or a body that will not parse. The status enum
  # calls that code `ok`, but this function's contract is a sentence, so it must
  # not hand back nothing.
  for (code in c(200L, 201L, 204L)) {
    msg <- http_error_message("S", http = code)
    expect_type(msg, "character")
    expect_length(msg, 1L)
    expect_match(msg, "Could not retrieve")
  }
})

test_that("a 2xx with an unreadable body still reaches the caller with a message", {
  # The end to end version of the above, which is the path that actually
  # produces it.
  breaker_reset()
  cache_reset()
  httr2::local_mocked_responses(function(req) {
    httr2::response(
      status_code = 200,
      headers = list(`content-type` = "application/json"),
      body = charToRaw("{not json")
    )
  })

  res <- get_json("https://mock.test", path = "x", source = "S")

  expect_identical(res$status, "error")
  expect_match(res$error, "Could not retrieve")
})

test_that("a 408 says it timed out rather than something generic", {
  # classify_http() has always called 408 a timeout, but the message used to be
  # the generic one, so the envelope said `timeout` while the sentence a user
  # read said "could not retrieve". They agree now.
  expect_match(http_error_message("S", http = 408L), "took too long")
  expect_identical(classify_http(408L), "timeout")
})

test_that("http_error_message never leaks technical detail to a user", {
  raw <- "curl: (6) Could not resolve host: gnomad.test"
  msg <- http_error_message("gnomAD", condition = simpleError(raw))
  expect_false(grepl("curl", msg, fixed = TRUE))
  expect_false(grepl("gnomad.test", msg, fixed = TRUE))
})

test_that("every status has one sentence, and the constructors use it", {
  # These used to be two sets, one in http_error_message() and one hardcoded in
  # each constructor, and they had drifted. A constructor and the message
  # function must not be able to disagree about the same outcome.
  expect_identical(
    status_no_data(source = "S", http = 404L)$error,
    http_error_message("S", http = 404L)
  )
  expect_identical(
    status_rate_limited(source = "S")$error,
    http_error_message("S", http = 429L)
  )
  expect_identical(
    status_timeout(source = "S")$error,
    http_error_message("S", condition = simpleError("Timeout was reached"))
  )
  expect_identical(
    status_error(source = "S", http = 503L)$error,
    http_error_message("S", http = 503L)
  )
})

test_that("an override replaces the wording everywhere", {
  withr::local_options(
    biohttp.status_message = function(source, status, http, condition) {
      paste0("[", source, "/", status, "]")
    }
  )

  expect_identical(status_message("S", "timeout"), "[S/timeout]")
  expect_identical(http_error_message("S", http = 404L), "[S/no_data]")
  # The constructors route through it too, which is what the caller actually
  # renders.
  expect_identical(status_skipped(source = "S")$error, "[S/skipped]")
  expect_identical(status_error(source = "S", http = 503L)$error, "[S/error]")
})

test_that("an override reaches a message from a real performed call", {
  # Overriding the function in isolation is not the point; it has to reach the
  # envelope a caller gets back.
  breaker_reset()
  cache_reset()
  withr::local_options(
    biohttp.status_message = function(source, status, http, condition) {
      paste0("custom ", status)
    }
  )
  httr2::local_mocked_responses(function(req) {
    httr2::response(status_code = 503)
  })

  res <- get_json("https://mock.test", path = "x", source = "S")

  expect_identical(res$status, "error")
  expect_identical(res$error, "custom error")
})

test_that("an override that raises falls back instead of propagating", {
  # The package promises a call returns a value and never raises. An override
  # runs on the failure path, which is exactly where someone else's bug could
  # break that promise.
  withr::local_options(
    biohttp.status_message = function(source, status, http, condition) {
      stop("override is broken")
    }
  )

  expect_no_error(msg <- status_message("S", "timeout"))
  expect_identical(msg, "S took too long to respond. Please try again.")
})

test_that("an override returning something unusable falls back", {
  # Returning NULL for the cases you do not care about is the documented way to
  # override only some of them, so it has to be a clean fall-through.
  unusable <- list(NULL, NA_character_, character(0), c("a", "b"), 42, "")
  for (bad in unusable) {
    withr::local_options(
      biohttp.status_message = function(source, status, http, condition) bad
    )
    expect_identical(
      status_message("S", "timeout"),
      "S took too long to respond. Please try again."
    )
  }
})

test_that("ok and stale carry no message", {
  expect_null(status_message("S", "ok"))
  expect_null(status_message("S", "stale"))
})

test_that("graphql_error catches a 200 body carrying an errors array", {
  clean <- status_ok(data = list(data = list(x = 1)), source = "G")
  expect_null(graphql_error(clean, "G"))

  queried <- status_ok(data = list(errors = list(list(message = "bad"))), "G")
  err <- graphql_error(queried, "G")
  expect_false(err$ok)
  expect_identical(err$status, "error")
  expect_match(err$detail, "graphql")
})

gene_batch <- function() {
  status_ok(
    data = list(
      data = list(g1 = list(id = "ENSG00000012048"), g2 = NULL),
      errors = list(
        list(message = "Gene not found", path = list("g2")),
        list(message = "Variant not found", path = list("g1", "variants", 3L))
      )
    ),
    source = "G"
  )
}

test_that("graphql_error puts the messages in detail (#49)", {
  err <- graphql_error(gene_batch(), "G")
  expect_identical(err$status, "error")
  expect_identical(
    err$detail,
    "graphql errors: Gene not found; Variant not found"
  )
})

test_that("partial = TRUE passes data that came with field errors (#49)", {
  expect_null(graphql_error(gene_batch(), "G", partial = TRUE))

  # No data at all, such as a syntax error, still fails.
  syntax <- status_ok(
    data = list(data = NULL, errors = list(list(message = "Syntax Error"))),
    source = "G"
  )
  expect_identical(graphql_error(syntax, "G", partial = TRUE)$status, "error")
})

test_that("an empty errors array is not an error", {
  res <- status_ok(data = list(data = list(x = 1), errors = list()), "G")
  expect_null(graphql_error(res, "G"))
})

test_that("graphql_field_errors lists each error with its path (#49)", {
  errs <- graphql_field_errors(gene_batch())
  expect_identical(
    errs,
    data.frame(
      message = c("Gene not found", "Variant not found"),
      path = c("g2", "g1.variants.3"),
      stringsAsFactors = FALSE
    )
  )

  no_path <- status_ok(data = list(errors = list(list(message = "bad"))))
  expect_identical(graphql_field_errors(no_path)$path, NA_character_)

  none <- graphql_field_errors(status_ok(data = list(data = list(x = 1))))
  expect_identical(nrow(none), 0L)
  expect_identical(names(none), c("message", "path"))

  # A text body or a failed call has no errors array to read.
  expect_identical(nrow(graphql_field_errors(status_ok(data = "a\tb"))), 0L)
  expect_identical(nrow(graphql_field_errors(status_error("G"))), 0L)
})

test_that("graphql_error passes a transport failure straight through", {
  failed <- status_error(source = "G", http = 503L, detail = "G returned 503")
  expect_identical(graphql_error(failed, "G"), failed)
})
