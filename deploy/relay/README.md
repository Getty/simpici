# GitHub webhook relay

`simpici-relay` is a small public edge service. It verifies a GitHub webhook
and sends only a bounded UDP poke to an internal `simpicid`; it neither shares
state with the daemon nor forwards a webhook body. `simpicid` still runs
`git ls-remote` and decides whether a ref changed.

## Network and TLS boundary

Put Caddy, nginx or another reverse proxy in front of the relay. The proxy
terminates TLS and renews certificates. The relay itself speaks plain HTTP,
binding to `127.0.0.1:8080` by default. The Compose example publishes its
container port only on the host loopback address, so the proxy can reach it
without exposing the relay port directly.

The proxy is the only Internet-facing component. Keep `simpicid` on an
internal network and set its `poke_listen` to an internal address, for example
`10.1.2.4:7480`. Firewall the UDP port to the relay hosts. Pokes are
intentionally unauthenticated: a forged datagram can cost one rate-limited
`git ls-remote`, but cannot supply a commit, jobs, credentials or a webhook
payload.

## Configure

Copy `relay.example.json` to `relay.json`, create `secrets/` with mode `0700`,
and create these files with mode `0600`. Both paths are ignored by Git:

```sh
install -d -m 0700 secrets
install -m 0600 /dev/null secrets/webhook-secret
printf '%s\n' "$GITHUB_WEBHOOK_SECRET" > secrets/webhook-secret
# Optional, when relay.json sets token_file:
install -m 0600 /dev/null secrets/github-events-token
printf '%s\n' "$GITHUB_EVENTS_TOKEN" > secrets/github-events-token
```

`secret_file` is required. It holds the GitHub webhook secret as one line.
`targets` maps a short name to an internal UDP `address:port`. `routes` are
ordered: the first route whose `repository` (`owner/name` or `owner/*`) and
Git ref patterns match wins. `as` optionally changes the target repository
entry name to the nonempty `name` of the receiving `simpicid` configuration.

Set `events` only when the Events API safety net is wanted. Each item names a
GitHub `users` or `orgs` account and a minimum interval. The `users` endpoint
is the named user's activity stream; it can include that user's private events
only when the token authenticates as that user with Events read permission,
and is public otherwise. The `orgs` endpoint lists public organisation events.
Neither endpoint is a complete repository or account audit feed. The relay
reads its first page and can recover only a `PushEvent` that page returns.

`token_file` is optional: with it, the relay authenticates as that token;
without it, the public API's lower unauthenticated limits apply. A configured
token file must be readable and contain one line. The relay uses HTTPS
certificate verification, remembers successfully handled event IDs from only
the current and preceding page (at most 200 per account), sends
`If-None-Match`, and obeys the larger of the configured interval and GitHub's
`X-Poll-Interval` response header. It accepts a new ETag only after a page was
decoded and every routed poke was sent; a failed send is retried when the page
is returned again. A configured token that disappears gets a fixed log line
and another attempt after the account interval. At most one due account is
requested per relay main-loop iteration, and the webhook listener is checked
before another account request begins.

Check the configuration before starting it:

```sh
docker compose run --rm relay --config /etc/simpici/relay.json --check
```

Then start the container:

```sh
docker compose up -d --build
```

The Compose file uses the regular SimpiCI image but overrides its default
`simpicid` entrypoint with `simpici-relay`. It mounts the configuration and
secrets read-only. Add the relay and its `simpicid` targets to an internal
container network appropriate for the host; the example target hostnames are
placeholders.

## GitHub setup and operations

Configure GitHub to deliver only `push` events to the proxy URL. The relay
accepts `ping` for setup verification, ignores other verified event types, and
rejects a bad signature before JSON decoding. A request is one connection,
POST-only, limited to 16 KiB of headers, 1 MiB of body and ten seconds of
reading. Do not send certificate or proxy credentials through this service.

Prefer a **GitHub App** subscribed to `push`, with read-only metadata access,
installed on the user account and each organisation. Its single webhook URL
covers every repository where it is installed, including user-owned
repositories. An organisation webhook is the alternative for repositories in
that organisation, but it does not cover user-owned repositories and needs
one hook per organisation. Creating the App or organisation hooks is an
operator step, not a SimpiCI configuration action.

Webhook delivery is the fast path. The optional GitHub Events API polling is a
best-effort missed-delivery fallback: GitHub documents event delivery latency,
and the endpoint coverage and first-page window above mean it does not
promise to find every lost webhook, private event or push performed by another
account. The daemon's ordinary per-repository Git polling interval is the final
backstop. A lost UDP poke is safe for the same reason. After a relay restart
the first Events page may be poked again; `simpicid`'s normal ref observation
makes that harmless.

Review relay logs for the fixed rejection and transport messages. They never
contain a webhook body or a secret. A `simpicid` malformed or unknown poke log
is limited to one line per minute, an entry is polled for pokes at most once
per ten seconds, and a loop drains at most 64 datagrams before returning to
normal polling and lease processing.
