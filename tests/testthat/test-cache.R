test_that("cache_key is stable, salt-sensitive, and a valid cachem key", {
  k1 <- cache_key("vep", "1-100-A-T", list(build = "GRCh38"))
  k2 <- cache_key("vep", "1-100-A-T", list(build = "GRCh38"))
  expect_identical(k1, k2)
  # cachem's validator allows lowercase letters and numbers only. It rejects
  # dots and dashes, so the rule is stricter than it looks and a url cannot be
  # a key directly.
  expect_match(k1, "^[a-z0-9]+$")
  expect_error(cache()$set("has.a.dot", 1))

  withr::local_envvar(BIOHTTP_CACHE_SALT = "a-different-deployment")
  k3 <- cache_key("vep", "1-100-A-T", list(build = "GRCh38"))
  expect_false(identical(k1, k3))
})

test_that("cache_key separates on every input", {
  base <- cache_key("vep", "1-100-A-T", list(build = "GRCh38"))
  by_source <- cache_key("gnomad", "1-100-A-T", list(build = "GRCh38"))
  by_key <- cache_key("vep", "1-100-A-G", list(build = "GRCh38"))
  by_params <- cache_key("vep", "1-100-A-T", list(build = "GRCh37"))

  expect_false(identical(base, by_source))
  expect_false(identical(base, by_key))
  expect_false(identical(base, by_params))
})

test_that("cached returns a stored success without refetching", {
  cache_reset()
  key <- cache_key("s", "k")
  calls <- 0L
  fetch <- function() {
    calls <<- calls + 1L
    status_ok(data = list(n = calls), source = "s")
  }
  first <- cached(key, fetch)
  second <- cached(key, fetch)

  expect_identical(calls, 1L)
  expect_identical(first$data$n, 1L)
  expect_identical(second$data$n, 1L)
})

# --- Per-call lifetime -------------------------------------------------------
# The clock is mocked rather than slept through, so the suite stays fast and
# the assertions are exact.

test_that("a long ttl outlives a short configured default", {
  # The case this exists for: a bulk table that took a minute to download should
  # not expire on the same clock as a one-record lookup. cachem's max_age is one
  # number for the whole memory tier, which is why expiry is carried per entry.
  withr::local_envvar(BIOHTTP_CACHE_TTL = "10")
  cache_reset()
  now <- 1000
  testthat::local_mocked_bindings(cache_now = function() now)
  key <- cache_key("s", "big-table")
  calls <- 0L
  fetch <- function() {
    calls <<- calls + 1L
    status_ok(data = "a\tb\n", source = "s")
  }

  cached(key, fetch, ttl = 86400)
  # Well past the configured 10 s, still inside the 86400 s asked for.
  now <- now + 3600
  cached(key, fetch, ttl = 86400)

  expect_identical(calls, 1L)
  cache_reset()
})

test_that("a short ttl expires and the next call fetches again", {
  withr::local_envvar(BIOHTTP_CACHE_TTL = "1800")
  cache_reset()
  now <- 1000
  testthat::local_mocked_bindings(cache_now = function() now)
  key <- cache_key("s", "short-lived")
  calls <- 0L
  fetch <- function() {
    calls <<- calls + 1L
    status_ok(data = list(n = calls), source = "s")
  }

  cached(key, fetch, ttl = 5)
  now <- now + 4
  expect_identical(cached(key, fetch, ttl = 5)$data$n, 1L)
  expect_identical(calls, 1L)

  now <- now + 2
  expect_identical(cached(key, fetch, ttl = 5)$data$n, 2L)
  expect_identical(calls, 2L)
  # An expired entry is dropped, not just skipped, so it stops taking up room.
  cache_reset()
})

test_that("the configured default applies when no ttl is passed", {
  withr::local_envvar(BIOHTTP_CACHE_TTL = "10")
  cache_reset()
  now <- 1000
  testthat::local_mocked_bindings(cache_now = function() now)
  key <- cache_key("s", "default-lifetime")
  calls <- 0L
  fetch <- function() {
    calls <<- calls + 1L
    status_ok(data = list(n = calls), source = "s")
  }

  cached(key, fetch)
  now <- now + 9
  cached(key, fetch)
  expect_identical(calls, 1L)

  now <- now + 2
  cached(key, fetch)
  expect_identical(calls, 2L)
  cache_reset()
})

test_that("an expired entry is removed from the store on read", {
  cache_reset()
  now <- 1000
  testthat::local_mocked_bindings(cache_now = function() now)
  key <- cache_key("s", "gone")
  cached(key, function() status_ok(data = 1, source = "s"), ttl = 5)
  expect_true(cache()$exists(key))

  now <- now + 10
  expect_null(cache_get(key))
  expect_false(cache()$exists(key))
  cache_reset()
})

test_that("ttl is validated on every entry point", {
  cache_reset()
  fetch <- function() status_ok(data = 1, source = "s")
  expect_error(cached(cache_key("s", "v"), fetch, ttl = 0), "positive")
  expect_error(cached(cache_key("s", "v"), fetch, ttl = -1), "positive")
  expect_error(cached(cache_key("s", "v"), fetch, ttl = "1h"), "positive")
  expect_error(cached(cache_key("s", "v"), fetch, ttl = c(1, 2)), "positive")
  expect_error(
    get_json("https://mock.test", path = "x", source = "s", ttl = 0),
    "positive"
  )
  expect_error(
    get_text("https://mock.test", path = "x", source = "s", ttl = 0),
    "positive"
  )
  expect_error(
    post_json("https://mock.test/x", body = list(), source = "s", ttl = 0),
    "positive"
  )
  expect_error(
    get_json_many(
      "https://mock.test",
      "x",
      list(list(q = "A")),
      source = "s",
      ttl = 0
    ),
    "positive"
  )
})

test_that("a ttl on the batched path is honored too", {
  breaker_reset()
  withr::local_envvar(BIOHTTP_CACHE_TTL = "10")
  cache_reset()
  now <- 1000
  testthat::local_mocked_bindings(cache_now = function() now)
  calls <- 0L
  httr2::local_mocked_responses(function(req) {
    calls <<- calls + 1L
    httr2::response(status_code = 200, body = charToRaw("a\tb\n"))
  })
  paths <- c("a.tsv", "b.tsv")
  queries <- list(list(), list())

  get_text_many("https://mock.test", paths, queries, source = "S", ttl = 3600)
  expect_identical(calls, 2L)

  now <- now + 600
  get_text_many("https://mock.test", paths, queries, source = "S", ttl = 3600)
  expect_identical(calls, 2L)

  # The single call sees the same entries, on the same clock.
  get_text("https://mock.test", path = "a.tsv", source = "S")
  expect_identical(calls, 2L)
  cache_reset()
})

test_that("a value set without an expiry is served as it is", {
  # A caller who writes through cache() directly gets no expiry, and that must
  # not become an error or a silent miss on the way back out.
  cache_reset()
  key <- cache_key("s", "raw")
  env <- status_ok(data = 1, source = "s")
  cache()$set(key, env)
  expect_identical(cache_get(key), env)
  cache_reset()
})

test_that("cached never stores a failure", {
  # The rule this guards: a cache that stores an error fallback poisons itself
  # for the life of the process, and every later lookup then serves the stored
  # failure instead of retrying. So a failure is refetched every time and the
  # call count keeps climbing.
  cache_reset()
  failures <- list(
    status_error(source = "s"),
    status_no_data(source = "s"),
    status_skipped(source = "s"),
    status_timeout(source = "s"),
    status_rate_limited(source = "s"),
    status_stale(data = list(x = 1), source = "s")
  )

  for (bad in failures) {
    key <- cache_key("s", paste0("k-", bad$status))
    calls <- 0L
    fetch <- function() {
      calls <<- calls + 1L
      bad
    }
    cached(key, fetch)
    cached(key, fetch)
    expect_identical(calls, 2L)
  }
})

test_that("every status level round-trips through the store intact", {
  cache_reset()
  envelopes <- list(
    status_ok(data = list(x = 1)),
    status_no_data(),
    status_stale(data = list(x = 1)),
    status_rate_limited(),
    status_timeout(),
    status_skipped(),
    status_error()
  )
  for (env in envelopes) {
    key <- cache_key("s", env$status)
    cache()$set(key, env)
    back <- cache()$get(key)
    expect_identical(back$status, env$status)
    expect_identical(back$ok, env$ok)
  }
})

test_that("the entry ceiling bounds the count, not just the bytes", {
  # max_size bounds bytes. A process answering many small responses stays well
  # under it while holding far more entries than intended, which is the case
  # this ceiling exists for.
  withr::local_envvar(BIOHTTP_CACHE_MAX_N = "2")
  cache_reset()

  for (i in 1:3) {
    cache()$set(
      cache_key("s", paste0("k", i)),
      status_ok(data = i, source = "s")
    )
  }

  expect_length(cache()$keys(), 2)
  # Least recently used goes first, so the oldest is the one dropped.
  expect_false(cache()$exists(cache_key("s", "k1")))
  expect_true(cache()$exists(cache_key("s", "k3")))
  cache_reset()
})

test_that("no entry ceiling is applied unless one is asked for", {
  # cachem's own default is Inf. Reading an unset variable must not quietly
  # introduce a bound that was never there.
  withr::local_envvar(BIOHTTP_CACHE_MAX_N = "")
  cache_reset()

  for (i in 1:5) {
    cache()$set(
      cache_key("s", paste0("n", i)),
      status_ok(data = i, source = "s")
    )
  }

  expect_length(cache()$keys(), 5)
  cache_reset()
})

test_that("the disk tier is off unless it is asked for", {
  # A library should not start writing to somebody's disk because they
  # installed it.
  withr::local_envvar(BIOHTTP_CACHE_DISK = "")
  cache_reset()
  expect_identical(class(cache())[1], "cache_mem")
  cache_reset()
})

test_that("the disk tier defaults to the user cache directory", {
  # The default used to be a relative path, which resolved against whatever
  # directory R was started in: two working directories meant two caches, and
  # CRAN policy is that a package writes outside tempdir() only where the user
  # expects it to. R_user_dir() is per-user and absolute, so neither holds.
  withr::local_envvar(BIOHTTP_CACHE_DIR = NA)

  # Pins the location, because which directory it is matters: R_user_dir() is
  # the one CRAN sanctions for a cache that outlives a session.
  expect_identical(cache_dir(), tools::R_user_dir("biohttp", "cache"))

  # And pins the property that made the old default wrong, which is the part a
  # future change to the line above still has to satisfy. Absolute on a POSIX
  # path and on a Windows drive letter. "data/cache" fails this; nothing else
  # here does, because a relative path is indistinguishable from an absolute one
  # until something resolves it against a working directory.
  expect_match(cache_dir(), "^(/|[A-Za-z]:)")

  # Deliberately not writing to it. A test that exercised the real default would
  # litter an actual user cache directory, which is the policy this default
  # exists to respect. The disk tier's write path is covered against a tempdir
  # in the tests below.
})

test_that("a blank BIOHTTP_CACHE_DIR falls back rather than meaning here", {
  # Same rule env_num() and env_flag() already followed. Sys.getenv()'s own
  # default only fires when the name is absent, so exporting it with no value
  # used to yield "", and "" as a cache directory is the working directory:
  # precisely the write-wherever-R-started behaviour this release removes.
  withr::local_envvar(BIOHTTP_CACHE_DIR = "")

  expect_identical(cache_dir(), tools::R_user_dir("biohttp", "cache"))
})

test_that("the disk tier layers on when enabled", {
  dir <- withr::local_tempdir()
  withr::local_envvar(BIOHTTP_CACHE_DISK = "true", BIOHTTP_CACHE_DIR = dir)
  cache_reset()
  expect_identical(class(cache())[1], "cache_layered")
  cache_reset()
})

test_that("an unusable disk directory degrades to memory rather than failing", {
  # This is what lets the same code run in a container with no writable volume.
  #
  # The path is a directory under a regular file, so dir.create() fails on every
  # platform. It has to be tested this way because cachem::cache_disk() does not
  # error on a bad directory: it warns and hands back a working-looking object,
  # and only a real write finds out. A tryCatch on construction alone passes
  # this setup and still crashes in production.
  blocker <- withr::local_tempfile()
  writeLines("not a directory", blocker)
  withr::local_envvar(
    BIOHTTP_CACHE_DISK = "true",
    BIOHTTP_CACHE_DIR = file.path(blocker, "cache")
  )
  cache_reset()

  expect_message(store <- suppressWarnings(cache()), "memory only")
  expect_identical(class(store)[1], "cache_mem")
  cache_reset()
})

test_that("a degraded cache still serves and stores in memory", {
  # Degrading has to leave a working cache, not a broken one.
  blocker <- withr::local_tempfile()
  writeLines("not a directory", blocker)
  withr::local_envvar(
    BIOHTTP_CACHE_DISK = "true",
    BIOHTTP_CACHE_DIR = file.path(blocker, "cache")
  )
  cache_reset()

  key <- cache_key("s", "degraded")
  calls <- 0L
  fetch <- function() {
    calls <<- calls + 1L
    status_ok(data = list(n = calls), source = "s")
  }
  suppressMessages(suppressWarnings({
    cached(key, fetch)
    cached(key, fetch)
  }))

  expect_identical(calls, 1L)
  cache_reset()
})

test_that("cache_reset empties the cache", {
  cache_reset()
  key <- cache_key("s", "persisted")
  cache()$set(key, status_ok(data = list(x = 1)))
  expect_false(cachem::is.key_missing(cache()$get(key)))

  cache_reset()
  expect_true(cachem::is.key_missing(cache()$get(key)))
})

test_that("a reference held across a reset still points at the live cache", {
  # Dropping the store unconditionally orphans anything a caller kept. Writes
  # through the orphan go where nothing else can see them and reads return
  # stale entries, with no error and no warning. The only symptom is a hit rate
  # quietly falling to zero.
  cache_reset()
  held <- cache()
  held$set(cache_key("s", "before"), status_ok(data = 1, source = "s"))

  cache_reset()

  expect_identical(held, cache())
  # A write through the held reference is visible to the rest of the package.
  key <- cache_key("s", "after")
  held$set(key, status_ok(data = 2, source = "s"))
  expect_false(is.null(cache_get(key)))
  cache_reset()
})

test_that("an in-place reset still clears every entry", {
  # Keeping the object must not mean keeping its contents.
  cache_reset()
  held <- cache()
  for (i in 1:3) {
    held$set(cache_key("s", paste0("e", i)), status_ok(data = i, source = "s"))
  }
  expect_length(held$keys(), 3)

  cache_reset()

  expect_length(held$keys(), 0)
  cache_reset()
})

test_that("changed settings still rebuild the store", {
  # The other half of the contract, and the reason cache_reset() cannot simply
  # always clear in place. Test isolation depends on a reset picking up a
  # changed BIOHTTP_CACHE_DIR or BIOHTTP_CACHE_DISK.
  withr::local_envvar(BIOHTTP_CACHE_DISK = "")
  cache_reset()
  memory_only <- cache()
  expect_identical(class(memory_only)[1], "cache_mem")

  dir <- withr::local_tempdir()
  withr::local_envvar(BIOHTTP_CACHE_DISK = "true", BIOHTTP_CACHE_DIR = dir)
  cache_reset()

  expect_identical(class(cache())[1], "cache_layered")
  expect_false(identical(memory_only, cache()))
  cache_reset()
})

test_that("a key never matches one stored under the 0.1.2 schema", {
  # 0.1.2 used schema "1" and reads whatever the store holds. An entry stored
  # by this version under a key 0.1.2 also computes would reach it as a
  # wrapper of value and expires_at instead of an envelope (#51).
  withr::local_envvar(BIOHTTP_CACHE_SALT = "")
  old_key <- rlang::hash(list(
    schema = "1",
    salt = "",
    source = "S",
    key = "GET https://example.org/x",
    params = NULL
  ))
  expect_false(identical(cache_key("S", "GET https://example.org/x"), old_key))
})

test_that("the disk probe leaves an entry under the old fixed key alone", {
  # The probe used one fixed key for every process, so processes sharing a
  # directory removed each other's probe and fell back to memory (#48).
  dir <- withr::local_tempdir()
  withr::local_envvar(BIOHTTP_CACHE_DISK = "true", BIOHTTP_CACHE_DIR = dir)
  shared <- cachem::cache_disk(dir = dir)
  shared$set("biohttpprobe", "another process")

  expect_false(is.null(disk_tier()))
  expect_identical(shared$get("biohttpprobe"), "another process")
  expect_setequal(shared$keys(), "biohttpprobe")
})

# --- Stale results -----------------------------------------------------------

test_that("an expired success answers for a failed refresh with stale = TRUE", {
  cache_reset()
  now <- 1000
  testthat::local_mocked_bindings(cache_now = function() now)
  key <- cache_key("s", "panel")
  cached(key, function() status_ok(data = "v1", source = "s"), ttl = 5)

  now <- now + 65
  res <- cached(
    key,
    function() status_timeout(source = "s", detail = "S timed out"),
    ttl = 5,
    stale = TRUE
  )
  expect_identical(res$status, "stale")
  expect_false(res$ok)
  expect_identical(res$data, "v1")
  expect_identical(body_or_null(res), "v1")
  expect_match(res$detail, "60 seconds past its lifetime", fixed = TRUE)
  expect_match(res$detail, "S timed out", fixed = TRUE)
  # Kept for the next failure, and replaced by the next success.
  expect_true(cache()$exists(key))
  res <- cached(key, function() status_ok(data = "v2"), ttl = 5, stale = TRUE)
  expect_identical(res$status, "ok")
  expect_identical(cache_get(key)$data, "v2")
  cache_reset()
})

test_that("without stale an expired entry is dropped and the failure returned", {
  cache_reset()
  now <- 1000
  testthat::local_mocked_bindings(cache_now = function() now)
  key <- cache_key("s", "panel")
  cached(key, function() status_ok(data = "v1", source = "s"), ttl = 5)

  now <- now + 10
  res <- cached(key, function() status_error(source = "s"), ttl = 5)
  expect_identical(res$status, "error")
  expect_false(cache()$exists(key))
  cache_reset()
})

test_that("an answer from the source is returned, not covered with the old copy", {
  cache_reset()
  now <- 1000
  testthat::local_mocked_bindings(cache_now = function() now)
  key <- cache_key("s", "panel")
  cached(key, function() status_ok(data = "v1", source = "s"), ttl = 5)

  now <- now + 10
  res <- cached(key, function() status_no_data(source = "s"), stale = TRUE)
  expect_identical(res$status, "no_data")
  # A 401 for a revoked token is an answer too.
  res <- cached(key, function() status_error("s", http = 401L), stale = TRUE)
  expect_identical(res$status, "error")
  # A 503 is an outage.
  res <- cached(key, function() status_error("s", http = 503L), stale = TRUE)
  expect_identical(res$status, "stale")
  cache_reset()
})

test_that("a stale result keeps the wait a rate-limited refresh asked for", {
  cache_reset()
  now <- 1000
  testthat::local_mocked_bindings(cache_now = function() now)
  key <- cache_key("s", "panel")
  cached(key, function() status_ok(data = "v1", source = "s"), ttl = 5)

  now <- now + 10
  res <- cached(
    key,
    function() status_rate_limited(source = "s", retry_after = 30),
    stale = TRUE
  )
  expect_identical(res$status, "stale")
  expect_equal(res$retry_after, 30)
  cache_reset()
})

test_that("get_json and get_json_many serve stale data when asked to", {
  breaker_reset()
  ratelimit_reset()
  cache_reset()
  now <- 1000
  testthat::local_mocked_bindings(cache_now = function() now)
  up <- TRUE
  httr2::local_mocked_responses(function(req) {
    if (!up) {
      return(httr2::response(status_code = 500))
    }
    httr2::response(
      status_code = 200,
      headers = list(`content-type` = "application/json"),
      body = charToRaw(paste0('{"path":"', basename(req$url), '"}'))
    )
  })

  get_json("https://mock.test", path = "a", source = "S", ttl = 5)
  get_json_many("https://mock.test", path = c("b", "c"), source = "S", ttl = 5)

  up <- FALSE
  now <- now + 10
  one <- get_json(
    "https://mock.test",
    path = "a",
    source = "S",
    max_tries = 1,
    stale = TRUE
  )
  expect_identical(one$status, "stale")
  expect_identical(one$data$path, "a")

  many <- get_json_many(
    "https://mock.test",
    path = c("b", "c", "d"),
    source = "S",
    max_tries = 1,
    stale = TRUE
  )
  expect_identical(
    vapply(many, function(r) r$status, character(1)),
    c("stale", "stale", "error")
  )
  expect_identical(many[[2]]$data$path, "c")
  cache_reset()
})
