# The response cache.
#
# A thin wrapper over cachem with one policy: only a success is stored. This is
# not a caching library and is not trying to become one.
#
# httr2::req_cache() is deliberately not used. It only caches GET 200s carrying
# cache headers, and many of the calls this serves are header-less POSTs.

# Part of every cache key. Bumping it gives every entry a new key, so one
# version of biohttp never reads an entry that another version stored in a
# shape it cannot read. Schema "2" stores each value with its own expiry, and
# 0.1.2, on schema "1", would hand that wrapper back as the result (#51).
CACHE_SCHEMA <- "2"

cache_salt <- function() {
  env_chr("BIOHTTP_CACHE_SALT", "")
}

# tools::R_user_dir() is the location CRAN sanctions for a package that caches
# across sessions, and it is per-user rather than per-directory. The old default
# was relative, so it resolved against whatever directory R happened to start
# in: a second working directory silently got a second cache, and a process
# started somewhere unwritable found out at the first write rather than at
# startup.
cache_dir <- function() {
  env_chr("BIOHTTP_CACHE_DIR", tools::R_user_dir("biohttp", "cache"))
}

# The disk tier is opt-in and off by default. A library should not start writing
# to somebody's disk because they installed it; a consumer that wants a cache
# surviving a restart asks for one.
cache_disk_enabled <- function() {
  env_flag("BIOHTTP_CACHE_DISK", default = FALSE)
}

# Built lazily on first use so the directory, and any environment override a
# test points at a tempdir, is read then rather than at load time.
cache_store <- new.env(parent = emptyenv())

# Everything build_cache() reads. Recorded alongside the store so cache_reset()
# can tell a reset that only needs the entries cleared from one that needs a
# differently configured store.
#
# BIOHTTP_CACHE_SALT is deliberately absent: it changes cache keys, not the
# object holding them, so it never requires a rebuild. BIOHTTP_CACHE_TTL is
# absent for the same reason: it is read at each store, not at build time. See
# cache_set().
cache_config <- function() {
  list(
    max_size = env_num("BIOHTTP_CACHE_MAX_SIZE", 256 * 1024^2),
    max_n = env_num("BIOHTTP_CACHE_MAX_N", Inf),
    disk = cache_disk_enabled(),
    dir = cache_dir(),
    disk_ttl = env_num("BIOHTTP_CACHE_DISK_TTL", 7 * 24 * 3600)
  )
}

# Build the disk tier, or return NULL if it will not actually work.
#
# cachem::cache_disk() does NOT error when it cannot create the directory. It
# emits a warning and hands back a normal-looking object, and the failure
# surfaces later on a real set(), in the middle of a call. So constructing it is
# not proof that it works: write one probe entry and read it back before
# trusting it. The apps this serves run in containers with no writable volume,
# where that distinction is the difference between degrading and crashing.
disk_tier <- function() {
  disk <- tryCatch(
    cachem::cache_disk(
      dir = cache_dir(),
      max_age = env_num("BIOHTTP_CACHE_DISK_TTL", 7 * 24 * 3600),
      evict = "lru"
    ),
    error = function(e) NULL,
    warning = function(w) NULL
  )
  if (is.null(disk)) {
    return(NULL)
  }
  # The probe key is unique to this process and this moment. With one fixed
  # key, processes sharing a directory removed each other's probe, and the
  # loser ran on memory alone for the rest of its life (#48). A process id
  # alone repeats across containers, hence the time. cachem keys are lowercase
  # letters and numbers only, so no separator.
  probe <- sprintf(
    "biohttpprobe%d%.0f",
    Sys.getpid(),
    as.numeric(Sys.time()) * 1e6
  )
  usable <- tryCatch(
    {
      disk$set(probe, TRUE)
      hit <- isTRUE(disk$get(probe))
      disk$remove(probe)
      hit
    },
    error = function(e) FALSE,
    warning = function(w) FALSE
  )
  if (isTRUE(usable)) disk else NULL
}

build_cache <- function() {
  # Three ceilings, because they bound different things and a cache can blow
  # through one while sitting comfortably inside the others. max_size bounds
  # bytes, which a long-running process answering many small responses can stay
  # under while still accumulating far more entries than intended, so max_n
  # bounds the count separately. Its default is cachem's own Inf, so a caller
  # who does not set it sees no change.
  #
  # Age is deliberately NOT one of them. cachem's max_age is one number for the
  # whole store, and a per-call ttl needs one number per entry, so expiry is
  # carried inside each stored value instead and enforced on read by
  # cache_get(). An entry past its time therefore sits in memory until it is
  # read or evicted by the size or count ceiling, which is what those two
  # ceilings are for.
  mem <- cachem::cache_mem(
    max_age = Inf,
    max_size = env_num("BIOHTTP_CACHE_MAX_SIZE", 256 * 1024^2),
    max_n = env_num("BIOHTTP_CACHE_MAX_N", Inf),
    evict = "lru"
  )
  if (!cache_disk_enabled()) {
    return(mem)
  }
  # Disk is a best effort even once asked for. An unusable directory degrades to
  # memory-only rather than failing, which is what lets the same code run in a
  # container with no writable volume.
  disk <- disk_tier()
  if (is.null(disk)) {
    # Said once per store, so a process that stopped sharing the disk cache
    # shows up in its log.
    message(
      "biohttp: the disk cache at ",
      cache_dir(),
      " could not be used, so this process caches in memory only."
    )
    return(mem)
  }
  cachem::cache_layered(mem, disk)
}

#' The cache store
#'
#' The `cachem` object backing [cached()]. Memory-only unless
#' `BIOHTTP_CACHE_DISK` asks for the disk tier, in which case the two are
#' layered. Built on first use.
#'
#' It is safe to hold the returned object. [cache_reset()] clears it in place
#' rather than replacing it, unless a cache setting has changed, in which case a
#' differently configured store genuinely has to be built. See [cache_reset()].
#'
#' @return A `cachem` cache object.
#'
#' @examples
#' cache_reset()
#' class(cache())[1]
#'
#' @export
cache <- function() {
  if (is.null(cache_store$store)) {
    cache_store$store <- build_cache()
    cache_store$config <- cache_config()
  }
  cache_store$store
}

#' Empty the cache
#'
#' Removes every entry. Which of two things happens underneath depends on
#' whether the cache settings have changed since the store was built:
#'
#' \describe{
#'   \item{Settings unchanged}{The existing store is cleared in place, so a
#'     reference taken from [cache()] earlier stays valid and keeps pointing at
#'     the live cache. This is the ordinary case.}
#'   \item{Settings changed}{The store is dropped so the next [cache()] builds
#'     one from the new settings. Tests rely on this after pointing
#'     `BIOHTTP_CACHE_DIR` at a fresh tempdir or toggling
#'     `BIOHTTP_CACHE_DISK`.}
#' }
#'
#' The in-place branch exists because dropping unconditionally silently orphans
#' any held reference: writes through it go somewhere nothing else can see, and
#' the only symptom is a hit rate quietly falling to zero. A reference held
#' across a genuine settings change is still orphaned, but nothing changes cache
#' settings mid-run except a test suite, and those do not hold references.
#'
#' @return `NULL`, invisibly.
#'
#' @examples
#' held <- cache()
#' cache_reset()
#' identical(held, cache())
#'
#' @export
cache_reset <- function() {
  unchanged <- !is.null(cache_store$store) &&
    identical(cache_store$config, cache_config())
  if (unchanged) {
    cache_store$store$reset()
  } else {
    cache_store$store <- NULL
    cache_store$config <- NULL
  }
  invisible(NULL)
}

# The clock, as a function so a test can move it rather than sleep through a
# ttl.
cache_now <- function() {
  as.numeric(Sys.time())
}

# The lifetime an entry gets when the caller did not name one.
cache_ttl_default <- function() {
  env_num("BIOHTTP_CACHE_TTL", 1800)
}

# NULL means the configured default. Anything else has to be one positive
# number of seconds, and a zero or a negative would store an entry that is
# already a miss, which is a caller error worth naming.
check_ttl <- function(ttl) {
  if (is.null(ttl)) {
    return(cache_ttl_default())
  }
  ok <- is.numeric(ttl) && length(ttl) == 1L && !is.na(ttl) && ttl > 0
  if (!ok) {
    stop(
      "`ttl` must be NULL or a single positive number of seconds",
      call. = FALSE
    )
  }
  ttl
}

# Store a value with its own expiry.
#
# cachem 1.1.0 has no per-entry age: set() takes a key and a value, and max_age
# is one number for the whole store. A bulk table that took a minute to
# download has no business expiring on the same clock as a one-record lookup,
# so the expiry rides inside the stored value and cache_get() checks it. The
# disk tier keeps its own max_age as a hard ceiling on top of this.
cache_set <- function(key, value, ttl = NULL) {
  ttl <- check_ttl(ttl)
  entry <- structure(
    list(value = value, expires_at = cache_now() + ttl),
    class = "biohttp_cache_entry"
  )
  cache()$set(key, entry)
}

# Look an entry up: NULL when there is none, otherwise the value, whether it
# is still fresh, and when it expired or will.
#
# cache_layered's get() takes only `key` and returns cachem's key_missing
# sentinel when absent, so that becomes NULL. An entry past its expiry is a
# miss too, and is dropped so it stops taking up room, unless the caller asked
# to keep it as a fallback for a failed refresh (see cached()). A value that
# was put in by hand instead of through cache_set() has no expiry and is
# always fresh.
cache_lookup <- function(key, keep_expired = FALSE) {
  val <- cache()$get(key)
  if (cachem::is.key_missing(val)) {
    return(NULL)
  }
  if (!inherits(val, "biohttp_cache_entry")) {
    return(list(value = val, fresh = TRUE, expires_at = Inf))
  }
  fresh <- val$expires_at > cache_now()
  if (!fresh && !isTRUE(keep_expired)) {
    cache()$remove(key)
    return(NULL)
  }
  list(value = val$value, fresh = fresh, expires_at = val$expires_at)
}

# The value of a fresh entry, or NULL.
cache_get <- function(key) {
  hit <- cache_lookup(key)
  if (is.null(hit)) NULL else hit$value
}

# A failed refresh of an expired success, answered with that success as a
# stale envelope. Only an outage falls back: no response, a 5xx, a timeout, a
# rate limit, or an open breaker. A no_data, or a 4xx such as a 401 for a
# revoked token, is the source's answer for this query now, so the old copy
# is out of date, not a stand-in for an answer that did not arrive.
is_outage <- function(res) {
  isTRUE(res$status %in% c("timeout", "rate_limited", "skipped")) ||
    (identical(res$status, "error") && (is.na(res$http) || res$http >= 500L))
}

serve_stale <- function(hit, res) {
  if (is.null(hit) || hit$fresh || !is_outage(res)) {
    return(res)
  }
  old <- hit$value
  envelope(
    "stale",
    data = old$data,
    source = old$source %||% res$source,
    detail = sprintf(
      "Served a cached copy %.0f seconds past its lifetime, because the refresh failed: %s",
      cache_now() - hit$expires_at,
      res$detail %||% res$status
    ),
    # When the refresh was rate limited, the wait it asked for still applies.
    retry_after = res$retry_after %||% NA_real_
  )
}

#' Build a cache key
#'
#' A stable lowercase-hex hash. `cachem` keys may contain only lowercase
#' letters and numbers, so a URL cannot be one directly and the inputs are
#' hashed instead. `rlang::hash()` returns lowercase hex, which satisfies the
#' rule.
#'
#' The salt and the schema version are inside the hash, so changing either
#' yields a fresh keyspace. Set `BIOHTTP_CACHE_SALT` per deployment: a shared
#' disk cache would otherwise collide across app versions, and it would leak
#' which queries were run to anyone able to probe it.
#'
#' **Put anything that changes the answer into `params`, credentials
#' included.** The wrappers pass their `headers` through, because two callers
#' hitting the same URL with different tokens can legitimately get different
#' responses, and keying on the URL alone would serve one caller's data to the
#' other. The cost is that rotating a token misses the cache once, which is the
#' right trade.
#'
#' @param source A friendly label for the service.
#' @param key Something identifying the call, usually the method and URL.
#' @param params Anything else that changes the answer, such as a POST body.
#'
#' @return A single string.
#'
#' @examples
#' cache_key("gnomAD", "GET https://example.org/v1/gene/BRCA1")
#' cache_key("gnomAD", "POST https://example.org/graphql", list(q = "BRCA1"))
#'
#' @export
cache_key <- function(source, key, params = NULL) {
  rlang::hash(list(
    schema = CACHE_SCHEMA,
    salt = cache_salt(),
    source = source,
    key = key,
    params = params
  ))
}

#' Serve from cache, or fetch and cache a success
#'
#' Returns a cached result for `key` if there is one, otherwise runs `fetch()`
#' and stores the result only when it succeeded.
#'
#' **A failure is never cached.** This is the single most important rule in the
#' package. A cache that stores an error fallback poisons itself for the life of
#' the R process, and every later lookup then serves the stored failure instead
#' of retrying. Storing only successes means a transient outage resolves itself
#' the moment the source comes back.
#'
#' @param key A key from [cache_key()].
#' @param fetch A function of no arguments returning an envelope.
#' @param ttl Seconds a stored success stays fresh. `NULL`, the default, means
#'   the configured lifetime from `BIOHTTP_CACHE_TTL`. Pass a longer one for a
#'   bulk file that should outlive the ordinary lookups around it. The disk
#'   tier's own `BIOHTTP_CACHE_DISK_TTL` still caps it.
#' @param stale Whether an expired success answers for a refresh that failed.
#'   See the section on stale results.
#'
#' @section Stale results:
#' With `stale = TRUE`, an expired success is kept when it is read, and
#' `fetch()` runs as usual. When the refresh meets an outage (`timeout`,
#' `rate_limited`, `skipped`, or an `error` with no response or a 5xx), the
#' old data comes back with status `stale`, and `detail` says how old it is
#' and why the refresh failed. A refresh that succeeds replaces the old copy.
#' A `no_data` refresh, or a 4xx such as a 401, is returned as it is, because
#' the source has answered.
#'
#' A stale result is never stored, so the next call tries the source again.
#' An expired entry stays in the store until a refresh replaces it, a call
#' without `stale` reads it, or the size and count ceilings evict it. The disk
#' tier drops it after `BIOHTTP_CACHE_DISK_TTL`.
#'
#' @return The envelope, from the cache or from `fetch()`.
#'
#' @examples
#' cache_reset()
#' key <- cache_key("demo", "GET /x")
#' cached(key, function() status_ok(data = list(n = 1), source = "demo"))
#'
#' # A failure runs fetch() again every time.
#' bad <- cache_key("demo", "GET /y")
#' cached(bad, function() status_error(source = "demo"))
#'
#' # A bulk table that is worth keeping for a day.
#' big <- cache_key("demo", "GET_TEXT /table.tsv")
#' cached(big, function() status_ok(data = "a\tb\n"), ttl = 86400)
#'
#' # An expired success answers for a failed refresh.
#' table <- cache_key("demo", "GET /panel")
#' cached(table, function() status_ok(data = "v1"), ttl = 0.1)
#' Sys.sleep(0.2)
#' cached(table, function() status_timeout(source = "demo"), stale = TRUE)$status
#'
#' @export
cached <- function(key, fetch, ttl = NULL, stale = FALSE) {
  cached_with(key, fetch, ttl, stale)
}

# cached(), and the host to count a hit against in transport_stats(). The
# wrappers know the host; a caller of cached() hands over a key only.
cached_with <- function(key, fetch, ttl = NULL, stale = FALSE, host = NULL) {
  ttl <- check_ttl(ttl)
  hit <- cache_lookup(key, keep_expired = stale)
  if (!is.null(hit) && hit$fresh) {
    if (!is.null(host)) {
      transport_stats_record(host, cache_hits = 1L)
    }
    return(hit$value)
  }
  res <- fetch()
  if (isTRUE(res$ok)) {
    cache_set(key, res, ttl)
    return(res)
  }
  serve_stale(hit, res)
}
