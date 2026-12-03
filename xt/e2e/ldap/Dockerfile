# OpenLDAP with a few people under dc=example,dc=com
FROM debian:bookworm
RUN echo 'slapd slapd/domain string example.com' | debconf-set-selections \
  && echo 'slapd shared/organization string Example Shop' | debconf-set-selections \
  && echo 'slapd slapd/password1 password admin' | debconf-set-selections \
  && echo 'slapd slapd/password2 password admin' | debconf-set-selections \
  && apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends slapd ldap-utils \
  && rm -rf /var/lib/apt/lists/*
COPY people.ldif /people.ldif
RUN slapadd -l /people.ldif && chown -R openldap:openldap /var/lib/ldap
CMD ["slapd", "-d", "0", "-u", "openldap", "-g", "openldap", "-h", "ldap:///"]
