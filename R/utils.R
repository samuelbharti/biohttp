# Micro-utilities.
#
# pluck_at() and is_blank() are duplicated in shinykit on purpose. The
# alternative was for biohttp to depend on shinykit, which would drag shiny into
# a package whose whole point is being Shiny-free. Three lines each is a cheaper
# price than that dependency, so do not "fix" this by adding one.

`%||%` <- function(x, y) if (is.null(x)) y else x # nolint: object_name_linter.

# Cut a string to n characters and end it with "..." when cut. Used for text a
# service sent, which can be a whole HTML page.
truncate_text <- function(text, n = 300L) {
  if (nchar(text) > n) paste0(substr(text, 1L, n), "...") else text
}

#' Is a value blank
#'
#' TRUE for `NULL`, a zero-length value, `NA`, or a string that is empty once
#' trimmed. Used to drop empty query parameters so a request never sends
#' `param=` with nothing after it.
#'
#' @param x Any value.
#'
#' @return A single logical.
#'
#' @examples
#' is_blank(NULL)
#' is_blank("  ")
#' is_blank("gnomAD")
#'
#' @export
is_blank <- function(x) {
  is.null(x) ||
    length(x) == 0 ||
    (length(x) == 1 && (is.na(x) || identical(trimws(as.character(x)), "")))
}

#' Pull a value out of a nested list
#'
#' Walks a key path and returns `default` if any level is missing or `NULL`,
#' rather than erroring. Parsed JSON is deeply nested and frequently missing
#' branches, so this is the difference between a client that reads cleanly and
#' one buried in `if (!is.null(...))`.
#'
#' @param x A list, usually a parsed JSON body.
#' @param ... Keys to follow, outermost first. A name for an object, a
#'   number for a position in an array, so `"hits", 1, "symbol"` reads the
#'   symbol of the first hit. Inside an object, a number is read as a name,
#'   so `"result", 672, "name"` reads the record NCBI keys by the ID 672.
#' @param default Returned when any level of the path is missing or `NULL`.
#'
#' @return The value at the end of the path, or `default`.
#'
#' @examples
#' body <- list(data = list(gene = list(symbol = "BRCA1")))
#' pluck_at(body, "data", "gene", "symbol")
#' pluck_at(body, "data", "variant", "id", default = NA_character_)
#'
#' hits <- list(hits = list(list(symbol = "BRCA1"), list(symbol = "BRCA2")))
#' pluck_at(hits, "hits", 2, "symbol")
#' pluck_at(hits, "hits", 3, "symbol", default = NA_character_)
#'
#' @export
pluck_at <- function(x, ..., default = NULL) {
  # One list element per key, each keeping its type. c(...) turned a position
  # into a string, so a path could never step into an array (#54). A vector
  # passed as one argument is still split into keys, as before.
  keys <- do.call(c, lapply(list(...), as.list))
  for (key in keys) {
    if (is.null(x) || !is.list(x)) {
      return(default)
    }
    key <- as_key(x, key)
    if (!has_key(x, key)) {
      return(default)
    }
    x <- x[[key]]
  }
  if (is.null(x)) default else x
}

# A number is a position only in an array, which parses to a list with no
# names. In an object it is a name, as it was in 0.1.2, so an NCBI result keyed
# by gene ID still reads with pluck_at(body, "result", 672).
as_key <- function(x, key) {
  if (is.numeric(key) && !is.null(names(x))) as.character(key) else key
}

# A name present in x, or a position inside it. [[ errors on a position past
# the end, and pluck_at() promises a default there.
has_key <- function(x, key) {
  if (length(key) != 1L || is.na(key)) {
    return(FALSE)
  }
  if (is.numeric(key)) {
    return(key >= 1 && key <= length(x))
  }
  key %in% names(x)
}

# A positive number from an environment variable, else the default. A blank or
# malformed setting falls back rather than silently disabling a timeout or a
# cache, which is the failure mode that is hardest to notice.
env_num <- function(name, default) {
  raw <- Sys.getenv(name, unset = "")
  if (!nzchar(raw)) {
    return(default)
  }
  val <- suppressWarnings(as.numeric(raw))
  if (length(val) != 1L || is.na(val) || val <= 0) default else val
}

# A non-blank string from an environment variable, else the default. Same rule
# as env_num(): a blank setting is one nobody made. Sys.getenv()'s own default
# argument does not do this, because it only fires when the name is absent, and
# a deployment that exports a name with no value is common enough that the
# difference matters.
env_chr <- function(name, default) {
  raw <- Sys.getenv(name, unset = "")
  if (!nzchar(raw)) default else raw
}

# A logical from an environment variable. Anything not clearly true is false, so
# an opt-in stays off unless it was asked for unambiguously.
env_flag <- function(name, default = FALSE) {
  raw <- trimws(tolower(Sys.getenv(name, unset = "")))
  if (!nzchar(raw)) {
    return(default)
  }
  raw %in% c("1", "true", "yes", "on")
}
