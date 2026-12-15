# Failure messages.
#
# The wording lives here rather than at each call site so every consumer says
# the same thing about the same failure. `error` is the sentence a user reads;
# `detail` is what a log records. Keeping them apart is what lets an app render
# a clean failure card without leaking a stack trace into it.
#
# Every user-facing sentence in the package comes from status_message(). It used
# to be two sets, one here and one hardcoded in the status_*() constructors, and
# they had already drifted: three different sentences existed for "temporarily
# unavailable", differing only in whether they ended "Please try again." or
# "Please try again shortly." or nothing at all. That is the same
# copy-then-diverge this package was extracted to stop, so there is one set now.

# The built-in wording. Separate from status_message() so an override that
# returns something unusable has something to fall back to.
default_status_message <- function(source, status, http, condition) {
  if (identical(status, "no_data")) {
    return(paste0("No ", source, " data was found for this query."))
  }
  if (identical(status, "rate_limited")) {
    return(paste0(source, " is busy right now. Please try again in a moment."))
  }
  if (identical(status, "timeout")) {
    return(paste0(source, " took too long to respond. Please try again."))
  }
  if (identical(status, "skipped")) {
    return(paste0(source, " was skipped (host temporarily unreachable)."))
  }
  if (identical(status, "ok") || identical(status, "stale")) {
    return(NULL)
  }
  # Everything left is `error`, which splits on what we know about the failure.
  # A response that arrived reads differently from one that never did.
  if (!is.na(http)) {
    if (http >= 500) {
      return(paste0(source, " is temporarily unavailable. Please try again."))
    }
    return(paste0("Could not retrieve data from ", source, " right now."))
  }
  raw <- tolower(if (is.null(condition)) "" else conditionMessage(condition))
  if (
    grepl("resolve|name or service|dns|offline|could not connect|refused", raw)
  ) {
    return(paste0("Could not reach ", source, ". Check your connection."))
  }
  paste0(source, " is temporarily unavailable. Please try again.")
}

#' The user-facing sentence for an outcome
#'
#' Every `error` field in the package is produced here, so the seven statuses
#' cannot drift apart and an application can replace all of them at once.
#'
#' @section Supplying your own wording:
#' Set `biohttp.status_message` to a function of `source`, `status`, `http` and
#' `condition`. It is called instead of the built-in, and it is the way to keep
#' an app's own voice, or to localize, while adopting the transport:
#'
#' ```r
#' options(biohttp.status_message = function(source, status, http, condition) {
#'   if (identical(status, "timeout")) {
#'     paste0(source, " took too long. Please try again shortly.")
#'   } else {
#'     NULL  # fall through to the built-in for everything else
#'   }
#' })
#' ```
#'
#' Returning anything other than a single non-empty string falls back to the
#' built-in, so covering one case and leaving the rest is expected rather than
#' an error.
#'
#' **An override cannot break the return-a-value contract.** It runs inside a
#' `tryCatch()`, and a function that raises is treated as though it returned
#' nothing. This matters because the override runs on the failure path, which is
#' precisely where the package promises never to raise.
#'
#' @param source A friendly label for the service, for example `"gnomAD"`.
#' @param status One of [STATUS_LEVELS].
#' @param http An HTTP status code, or `NA_integer_` when no response arrived.
#' @param condition A caught condition, used when no response arrived.
#'
#' @return A single string, or `NULL` for a status that carries no message.
#'
#' @examples
#' status_message("gnomAD", "no_data")
#' status_message("gnomAD", "error", http = 503L)
#'
#' old <- options(
#'   biohttp.status_message = function(source, status, http, condition) {
#'     paste0(source, " says: ", status)
#'   }
#' )
#' status_message("gnomAD", "timeout")
#' options(old)
#'
#' @export
status_message <- function(
  source = "API",
  status = "error",
  http = NA_integer_,
  condition = NULL
) {
  override <- getOption("biohttp.status_message")
  if (is.function(override)) {
    msg <- tryCatch(
      override(
        source = source,
        status = status,
        http = http,
        condition = condition
      ),
      error = function(e) NULL
    )
    if (is.character(msg) && length(msg) == 1L && !is.na(msg) && nzchar(msg)) {
      return(msg)
    }
  }
  default_status_message(source, status, http, condition)
}

#' A user-facing sentence for a failed call
#'
#' Works out which status the failure is and asks [status_message()] for the
#' wording, so it honours `biohttp.status_message` like everything else. Pass
#' `http` for a response that arrived, or `condition` for a transport failure
#' where none did.
#'
#' @param source A friendly label for the service, for example `"gnomAD"`.
#' @param http An HTTP status code, or `NA_integer_` when no response arrived.
#' @param condition A caught condition, used only when `http` is `NA`.
#'
#' @return A single string.
#'
#' @examples
#' http_error_message("gnomAD", http = 404L)
#' http_error_message("gnomAD", http = 503L)
#' http_error_message("gnomAD", condition = simpleError("Timeout was reached"))
#'
#' @export
http_error_message <- function(
  source,
  http = NA_integer_,
  condition = NULL
) {
  status <- if (!is.na(http)) {
    # A 2xx reaching a function whose whole job is describing a failure means
    # the response arrived and was unusable anyway: a 200 carrying an HTML
    # error page, or a body that will not parse. classify_http() calls that
    # `ok`, which is right for the status enum and wrong here, because it would
    # leave this returning nothing when the contract is a sentence.
    classified <- classify_http(http)
    if (identical(classified, "ok")) "error" else classified
  } else if (is.null(condition)) {
    "error"
  } else {
    classify_condition(condition)
  }
  status_message(
    source = source,
    status = status,
    http = http,
    condition = condition
  )
}

#' Catch a GraphQL query error inside a 200
#'
#' GraphQL reports query errors in the body of an HTTP 200, as a top-level
#' `errors` array, so a 2xx status is not enough to call a call successful.
#'
#' Returns an error envelope for either kind of failure, transport or query, so
#' a GraphQL client collapses the two checks into one:
#'
#' ```r
#' res <- post_json(url, body, source = "gnomAD")
#' bad <- graphql_error(res, "gnomAD")
#' if (!is.null(bad)) return(bad)
#' ```
#'
#' The error messages go in `detail`, joined with `"; "`.
#'
#' @section Partial data:
#' A GraphQL response can carry data and errors together: when one field
#' fails, the others still resolve, and the failed one is `null` in `data`
#' with an entry in `errors`. The GraphQL spec has that entry name the field
#' in `path`, though not every service sends one. gnomAD answers an aliased
#' batch query that names one unknown gene this way, without a `path`. With
#' `partial = TRUE`, a response whose `data` is not `null` passes, and
#' [graphql_field_errors()] lists the fields that failed. Only a response with
#' no `data` at all is an error.
#'
#' @param res An envelope from [post_json()] or [perform()].
#' @param source A friendly label for the service.
#' @param partial Whether a response that carries data next to its errors
#'   passes. `FALSE` by default, so any error fails the call.
#'
#' @return The failing envelope, or `NULL` when the call succeeded.
#'
#' @examples
#' clean <- status_ok(data = list(data = list(gene = "BRCA1")), source = "G")
#' graphql_error(clean, "G")
#'
#' queried <- status_ok(data = list(errors = list(list(message = "bad"))))
#' graphql_error(queried, "G")$status
#'
#' # One alias failed, the other answered. A service that follows the spec
#' # names the failed field in `path`.
#' mixed <- status_ok(data = list(
#'   data = list(g1 = list(id = "ENSG00000012048"), g2 = NULL),
#'   errors = list(list(message = "Gene not found", path = list("g2")))
#' ))
#' graphql_error(mixed, "G")$detail
#' graphql_error(mixed, "G", partial = TRUE)
#'
#' @export
graphql_error <- function(res, source = "API", partial = FALSE) {
  if (!isTRUE(res$ok)) {
    return(res)
  }
  body <- res[["data"]]
  errors <- if (is.list(body)) body[["errors"]] else NULL
  if (length(errors) == 0L) {
    return(NULL)
  }
  if (isTRUE(partial) && !is.null(body[["data"]])) {
    return(NULL)
  }
  messages <- graphql_field_errors(res)$message
  messages <- messages[!is.na(messages)]
  status_error(
    source = source,
    http = res$http,
    error = paste0(source, " returned a query error."),
    detail = truncate_text(paste0(
      "graphql errors: ",
      if (length(messages)) paste(messages, collapse = "; ") else "no message"
    ))
  )
}

#' List the field errors of a GraphQL response
#'
#' One row per entry in the response's `errors` array, so a caller can mark
#' the fields, or the aliases, that failed while keeping the ones that
#' answered. See the partial data section of [graphql_error()].
#'
#' @param res An envelope from [post_json()] or [perform()].
#'
#' @return A data frame with one row per error and two character columns.
#'   `message` is the error's message. `path` joins the error's path with
#'   dots, such as `"g2"` or `"gene.variants.3"`, and is `NA` for an error
#'   with no path, such as a syntax error or an error from a service that
#'   leaves it out. Zero rows when there are no errors.
#'
#' @examples
#' # A service that follows the spec names the failed field in `path`.
#' res <- status_ok(data = list(
#'   data = list(g1 = list(id = "ENSG00000012048"), g2 = NULL),
#'   errors = list(list(message = "Gene not found", path = list("g2")))
#' ))
#' graphql_field_errors(res)
#'
#' @export
graphql_field_errors <- function(res) {
  body <- res[["data"]]
  errors <- if (is.list(body)) body[["errors"]] else NULL
  if (!is.list(errors) || length(errors) == 0L) {
    return(data.frame(
      message = character(),
      path = character(),
      stringsAsFactors = FALSE
    ))
  }
  field <- function(e, name) if (is.list(e)) e[[name]] else NULL
  data.frame(
    message = vapply(
      errors,
      function(e) {
        msg <- field(e, "message")
        if (is.character(msg) && length(msg) == 1L) msg else NA_character_
      },
      character(1)
    ),
    path = vapply(
      errors,
      function(e) {
        path <- unlist(field(e, "path"))
        if (length(path)) paste(path, collapse = ".") else NA_character_
      },
      character(1)
    ),
    stringsAsFactors = FALSE
  )
}
