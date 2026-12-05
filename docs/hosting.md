# Host Searchdesk

Push the reviewed Searchdesk working tree to GitHub. A private repository can serve a public app. Keep `.env`, backups, tokens and client data outside the repository. Start with a fresh hosted PostgreSQL database.

## Northflank Sandbox

Northflank advertises two always-on services, two jobs and one database within its $20/month free resource allowance. During setup, the Sandbox dashboard required card verification to provision PostgreSQL and sign into the CLI. Searchdesk uses the two services for Puma and Solid Queue. Allow one manual job for subsequent migrations. Check available service sizes and the Sandbox estimate in the dashboard before provisioning. [Northflank pricing](https://northflank.com/pricing)

1. Connect the GitHub repository and create a project on Northflank Cloud. Create a private PostgreSQL 18 addon with TLS. Link the addon's `POSTGRES_URI` into a project secret group with the alias `DATABASE_URL`. Set one persistent `SECRET_KEY_BASE` generated with `openssl rand -hex 64`. Share the group with the web service, worker and migration job. Set `APP_PROTOCOL=https`, `DATAFORSEO_ENABLED=false` and `SEARCHDESK_OWNER_CONTROLLED_AI=false` in the same group. [PostgreSQL and secret-group setup](https://northflank.com/docs/v1/application/databases-and-persistence/deploy-databases-on-northflank/deploy-postgresql-on-northflank)
2. Create a manual job that builds the root `Dockerfile` from the GitHub repository. Set its command to `bin/rails db:prepare`. Run it on the commit you plan to deploy and check that it exits successfully. [Manual jobs](https://northflank.com/docs/v1/application/run/run-an-image-once-or-on-a-schedule)
3. Create two combined services that build the same commit. For the web service, keep the default Puma command, expose HTTP port 3000 publicly and set the HTTP health check to `/up`. Copy its generated public hostname into `APP_HOST` in the secret group without the scheme or path. For the worker, set the command to `bin/worker` and remove any automatically detected public port. Disable continuous deployment for both services so you can run the migration job on each new commit before rolling that commit out. [Build and deploy](https://northflank.com/docs/v1/application/getting-started/build-and-deploy-your-code) · [Public ports](https://northflank.com/docs/v1/application/network/configure-ports) · [Command overrides](https://northflank.com/docs/v1/application/run/override-command-entrypoint)
4. Add `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD` and `MAIL_FROM` to the secret group, and verify delivery from the hosted worker. Follow the verification checks below.

## Production Google OAuth

Use a separate Google Cloud project for the hosted app. A project created in Personal mode cannot be converted. In Google Auth Platform, configure the app as **External** and prepare it for **In production**. The website home page (`/`) and Searchdesk privacy policy (`/privacy`) must be accessible without signing in. Register and verify the domain. [Google verification requirements](https://developers.google.com/identity/protocols/oauth2/production-readiness/sensitive-scope-verification)

Enable the Google Search Console API, Google Analytics Admin API and Google Analytics Data API. Declare only `https://www.googleapis.com/auth/webmasters.readonly` and `https://www.googleapis.com/auth/analytics.readonly` in Data Access. Create a Web application client with the exact HTTPS callback URLs `https://APP_HOST/search_console/callback` and `https://APP_HOST/analytics/callback`. Keep localhost clients in a development project. [Google OAuth configuration](https://support.google.com/cloud/answer/15544987)

Submit the brand and requested access for Google verification. Include the repair path to disconnect each connector and the optional Assistant data-sharing flow in the review materials. After approval, update `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` for both web and worker in the runtime secret group and restart them. Refresh tokens belong to the client that issued them. Ask existing workspace owners to use **Reconnect** for each integration. Keep the previous client available for rollback while verifying consent, property selection and a background refresh for the new client.

## Docker VM on Oracle Cloud

An Oracle Cloud Always Free Ampere A1 VM can run Caddy, Rails, Solid Queue and PostgreSQL on one server. Oracle documents a monthly compute allowance equivalent to 2 OCPUs and 12 GB of RAM, plus 200 GB of block storage. Capacity varies by home region and idle VMs can be reclaimed. The steps below also work on another Linux Docker VM. [Oracle Always Free resources](https://docs.oracle.com/en-us/iaas/Content/FreeTier/freetier_topic-Always_Free_Resources.htm)

1. Launch an Always Free-eligible Ubuntu Ampere A1 VM with a public IP. Install [Docker Engine and the Compose plugin](https://docs.docker.com/engine/install/ubuntu/), and make sure `openssl` is available. Allow inbound TCP 80 and 443 in the cloud firewall and host firewall. Limit SSH to the operator's IP. Point an `A` record for an existing hostname you control at the VM's public IPv4 address. [Caddy HTTPS requirements](https://caddyserver.com/docs/quick-starts/https)
2. Clone the repository on the VM. For a private repository, use a [read-only deploy key](https://docs.github.com/en/authentication/connecting-to-github-with-ssh/managing-deploy-keys#deploy-keys). From the repository root, replace `searchdesk.example.com` with the public DNS hostname. Run this block once. It refuses to overwrite an existing `.env`.

   ```sh
   (
     set -euC
     umask 077
     app_hostname=searchdesk.example.com
     app_secret=$(openssl rand -hex 64)
     database_password=$(openssl rand -hex 24)
     printf 'APP_HOST=%s\nSECRET_KEY_BASE=%s\nPOSTGRES_PASSWORD=%s\nDATAFORSEO_ENABLED=false\n' \
       "$app_hostname" "$app_secret" "$database_password" > .env
   )
   ```

3. For email verification and password recovery, set `SMTP_HOST`, `SMTP_PORT`, `SMTP_USER`, `SMTP_PASSWORD` and `MAIL_FROM` in the VM's `.env` using your mail provider's settings. Use STARTTLS, typically on port 587. Without SMTP, the app stores messages only in the private mail volume. OCI commonly blocks outbound port 25. [Oracle SMTP restriction](https://docs.oracle.com/en-us/iaas/releasenotes/changes/f7e95770-9844-43db-916c-6ccbaf2cfe24/index.htm)
4. Build and start the stack. The `prepare` service applies migrations before Rails and Solid Queue start. Caddy waits for Rails to pass its health check and obtains a public TLS certificate.

   ```sh
   docker compose -f compose.yaml -f compose.hosted.yaml config --quiet
   docker compose -f compose.yaml -f compose.hosted.yaml up --build --detach --wait
   docker compose -f compose.yaml -f compose.hosted.yaml ps -a
   ```

## Verify and update

- Confirm that `https://YOUR_HOST/up` returns HTTP 200 from outside the host and that the HTTP URL redirects to HTTPS. Open the sign-in page, create a test account and choose a fictional Demo site. Check **Schedules** after the five-minute scheduler has run and exercise password recovery through SMTP before onboarding real users.
- When connecting Google integrations, register `https://YOUR_HOST/search_console/callback` and `https://YOUR_HOST/analytics/callback` on the Google OAuth client. For a fresh installation, start with paid provider credentials and submissions disabled.
- For a VM update, pull the reviewed commit, rerun the build and start command, then repeat the health and worker checks. Keep the database volume and `.env` across updates.
- Keep encrypted off-host backups of PostgreSQL and the deployment secret and verify a restore before relying on the installation for customer data.

### Google Analytics reviewer access

For a temporary review on the live service, create a separate workspace with a dedicated owner login and one manual site whose hostname matches an authorized GA4 test web stream. Only provision the login once the runtime restriction is enabled. Keep this owner out of all other workspaces. Set `GOOGLE_ANALYTICS_REVIEW_WORKSPACE_ID`, `GOOGLE_ANALYTICS_REVIEW_CLIENT_ID` and `GOOGLE_ANALYTICS_REVIEW_CLIENT_SECRET` in the shared web and worker runtime. Keep the default Google credentials in place for existing grants. Use the OAuth project's registered Analytics callback on the production host.

Verify the login reaches Analytics through Integrations. Check that the consent screen uses the review client, an approved test property can be linked and the worker imports a report. Share only the temporary Searchdesk login through the verification case and have the reviewer authorize Google with their own account. Grant Viewer access to a dedicated GA4 test property if needed. After review, revoke the test grant and disable the reviewer login and its sessions before removing the review workspace settings.

### Invite-only testing for Google connections

Use a separate External OAuth project in Testing mode. Enable Analytics Admin, Analytics Data and Search Console, and register the hosted Analytics and Search Console callbacks. In **Audience → Test users**, add each person's Google account. They sign in to a separate Searchdesk workspace and connect a matching property they can access. Testing grants expire after seven days and can be renewed using Reconnect.

Set `GOOGLE_OAUTH_TEST_ENABLED=true`, `GOOGLE_OAUTH_TEST_CLIENT_ID`, and `GOOGLE_OAUTH_TEST_CLIENT_SECRET` on web and worker. Before enabling the flag, set `GOOGLE_OAUTH_LEGACY_WORKSPACE_IDS` to the comma-separated workspace IDs of existing Analytics and Search Console grants issued by the default client. Keep the reviewer workspace's existing configuration. Verify the configured client for a new site and each preserved connection before inviting users. Removing the test client requires reconnecting properties authorized through it.
