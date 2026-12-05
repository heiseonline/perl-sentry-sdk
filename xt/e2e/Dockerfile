# The application services of xt/e2e: Debian 12's Perl 5.36 with the
# distribution's packages, as a typical server installs them. The SDK is
# mounted from the checkout, not installed.
FROM debian:bookworm

RUN apt-get update \
  && apt-get install -y --no-install-recommends \
    perl libmojolicious-perl libplack-perl starman \
    libdbi-perl libdbd-mysql-perl libdbd-mariadb-perl \
    libwww-perl libio-socket-ssl-perl libnet-ssleay-perl \
    apache2 libapache2-mod-perl2 libcgi-application-perl \
    libcgi-application-dispatch-perl \
    libredis-perl libcache-memcached-perl \
    libcgi-fast-perl libfcgi-perl libtemplate-perl \
    libcgi-application-plugin-tt-perl \
    libdbix-class-perl libmongodb-perl libsearch-elasticsearch-perl \
    libnet-ldap-perl libsoap-lite-perl libhtml-template-perl \
    libxml-libxslt-perl libimage-magick-perl libmime-lite-perl \
    libpadwalker-perl libanyevent-perl libanyevent-http-perl libnet-amazon-s3-perl \
    libgraphics-magick-perl libarchive-zip-perl \
    cpanminus make \
  && rm -rf /var/lib/apt/lists/*
# Template Toolkit for Mojolicious, Twiggy and GraphQL::Client: Debian
# packages none of them
RUN cpanm -nq Mojolicious::Plugin::TtRenderer Twiggy GraphQL::Client && rm -rf /root/.cpanm

ENV PERL5LIB=/sdk/lib
WORKDIR /app
