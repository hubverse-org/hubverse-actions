# Install or update the R packages a GitLab validation job needs, and the
# system libraries they depend on (pak does both).
#
# Usage: Rscript install-deps.R <pak-spec>...
# EXTRA_PACKAGES, EXTRA_REPOSITORIES: newline-separated extra pak specs and
# package repositories.

env_lines <- function(name) {
  lines <- strsplit(Sys.getenv(name), "\n", fixed = TRUE)[[1]]
  lines[nzchar(lines)]
}

pkgs <- unique(c(commandArgs(trailingOnly = TRUE), env_lines("EXTRA_PACKAGES")))

os_codename <- function() {
  if (!file.exists("/etc/os-release")) {
    return(NA)
  }
  line <- grep("^VERSION_CODENAME=", readLines("/etc/os-release", warn = FALSE), value = TRUE)
  if (length(line) == 0) {
    return(NA)
  }
  gsub('^VERSION_CODENAME=|"', "", line[1])
}

# Posit Package Manager serves Linux binaries for the distributions it builds
# for, and answers 404 for any other. Asking it, rather than keeping a list of
# codenames, means a new release (Ubuntu 26.04 "resolute" in rocker/r-ver:4.6)
# gets binaries without a change here. Elsewhere packages build from source.
p3m_binaries <- function(codename) {
  if (is.na(codename) || !nzchar(codename)) {
    return(NULL)
  }
  url <- paste0("https://p3m.dev/cran/__linux__/", codename, "/latest")
  status <- tryCatch(
    attr(curlGetHeaders(paste0(url, "/src/contrib/PACKAGES")), "status"),
    error = function(e) NA
  )
  if (identical(status, 200L)) url
}
cran <- p3m_binaries(os_codename())
if (is.null(cran)) {
  message("No Posit Package Manager binaries for this OS; installing from source.")
  cran <- "https://cloud.r-project.org"
}

extra_repos <- env_lines("EXTRA_REPOSITORIES")
names(extra_repos) <- sprintf("EXTRA_%d", seq_along(extra_repos))
options(repos = c(extra_repos, CRAN = cran))

# pak's own repository holds a build with its dependencies bundled, so it
# installs on any Linux without compiling or system libraries. Built from CRAN
# source it needs the libcurl headers, which rocker/r-ver images do not have.
if (!requireNamespace("pak", quietly = TRUE)) {
  install.packages("pak", repos = sprintf(
    "https://r-lib.github.io/p/pak/stable/%s/%s/%s",
    .Platform$pkgType, R.Version()$os, R.Version()$arch
  ))
}

# Upgrading keeps a cached library on the latest releases, as GitHub's
# setup-r-dependencies does; packages already current are left alone. pak also
# installs the system libraries every package needs, including ones restored
# from the cache.
pak::pak(pkgs, upgrade = TRUE)
