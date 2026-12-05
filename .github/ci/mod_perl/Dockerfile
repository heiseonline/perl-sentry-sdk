# Apache 2.4 with mod_perl 2 and the prefork MPM from Debian 12 (Perl 5.36,
# mod_perl 2.0.12), for xt/mod_perl. Run from the repository root:
#
#   docker build -t sentry-sdk-mod-perl .github/ci/mod_perl
#   docker run --rm -v "$PWD:/src:ro" sentry-sdk-mod-perl
FROM debian:bookworm

RUN apt-get update \
  && apt-get install -y --no-install-recommends \
    apache2 libapache2-mod-perl2 libcgi-application-perl \
    libio-socket-ssl-perl libnet-ssleay-perl libpadwalker-perl \
  && rm -rf /var/lib/apt/lists/*

ENV SENTRY_TEST_MOD_PERL=1
WORKDIR /src
CMD ["prove", "-v", "xt/mod_perl/mod_perl.t"]
