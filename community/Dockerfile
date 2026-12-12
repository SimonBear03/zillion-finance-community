FROM postgres:16-trixie@sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a
RUN useradd --system --no-create-home finance_community
COPY finance-community-mcp finance-migrate /usr/local/bin/
COPY runtime-grants.sql identity.sql /opt/finance/
COPY postgres-entrypoint /usr/local/bin/finance-community-postgres
ENTRYPOINT ["/usr/local/bin/finance-community-postgres"]
