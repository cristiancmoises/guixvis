# Security

Guixvis is a local package explorer. Its HTTP API reads package metadata and
graphs; it has no endpoint for installation, removal, shell execution, or
changing profiles. Copying a displayed command does not run it.

## Boundaries

The server binds to `127.0.0.1` and checks both the peer address and the HTTP
Host header. Browser requests with an Origin must use the server's HTTP origin,
including its host and port. Malformed or duplicate Host/Origin headers and
cross-site fetches are rejected. Direct local clients can omit Origin. Security
headers, including the content security policy, apply to rejected responses
as well as successful ones.

Search length, result count, graph depth, graph size, request bodies, and
expensive concurrent requests are bounded. Non-empty request bodies are
rejected, including chunked bodies, and body inspection has a deadline.
When all four expensive-work slots are busy, the API returns HTTP 503 rather
than retaining a queue of requests and snapshots. Package metadata is rendered as
text. Homepage launchers allow HTTP(S) links. Command-copy helpers validate
package names and quote arguments; they do not interpolate metadata into a
shell that Guixvis executes.

Cache writes use a newly created private temporary file and an atomic rename.
Existing temporary-file paths are never opened with truncation. Snapshot reads
have a size limit; malformed snapshots are rejected. On Unix, snapshot opening
rejects symlinks, FIFOs, directories, and other non-regular files without
blocking on a FIFO. Validation applies to the opened file descriptor.
The `guix describe`
and indexing subprocesses have deadlines, bounded output, cancellation, and
owned process-group cleanup. Package and origin text is sanitized before
terminal rendering. Guile indexing runs the user's locally installed Guix,
so installed channels remain trusted code.

Exact package references require both an object ID and a content-scoped
snapshot token. Stale references return an error, not a same-name replacement.
Origin verification covers the selected launcher, system, and channel commits;
unverifiable or mutable local-module origins are labeled accordingly. This is
cache provenance, not a security audit of the channels themselves.

Installed state is read from the default profile's manifest. The reader parses
the file as data and never evaluates it. It accepts only a regular file, does not
block on a FIFO, and limits file size and nesting depth. Any error makes the
installed state unknown. The installed fields in the API contain package names,
versions and outputs, not the profile's path or its store items.

## Limits

There is no login or protection from a process already running as your user.
Do not expose the service through a public reverse proxy or bind it through
a tunnel for untrusted users. Loopback checks are not a replacement for
authentication on a shared network service. Local package metadata may reveal
which channels you use and which packages your default profile contains.

The Emacs client is restricted to loopback service addresses. It uses bundled
HTTP and JSON libraries, validates copied commands, and keeps package actions
under your control. Review copied commands, especially removals, before running
them in the intended profile.

Native Emacs requests omit cookies, bypass proxies and refuse redirects.
Replacing a request, changing major mode or closing a buffer cancels its owned
request; late callbacks cannot render into a newer view. Search and graph
responses are validated before becoming clickable package references. Graph
projections are bounded to 200 nodes and 3,000 edges, and navigation history
to 32 entries. Expired snapshot references clear the old view instead of
selecting a same-name replacement.
Graph versions are limited to 512 characters, preventing repeated edge
labels from amplifying a large metadata string. Local graph filters are
limited to 200 characters.

The client stops reading a response once it passes 8 MiB, closes the connection
and reports the error. The check runs after each chunk Emacs receives, so the
buffer can exceed the limit by one chunk. The client requests uncompressed
responses and refuses compressed ones. Emacs' JSON decoder
maps both JSON `false` and `null` to nil; metadata validation therefore cannot
distinguish those two values. These safeguards do not make an untrusted local
service safe in every respect.

## Reporting a problem

For a reproducible defect, include the Guixvis version, interface used, and a
small example. Remove tokens, private channel URLs, and personal paths from
logs. For a vulnerability that should not be public yet, use the repository
host's private vulnerability reporting option when available; otherwise contact
the maintainer privately before posting exploit details.

Maintainers should run `cargo audit` against `Cargo.lock`, review any finding
for reachability, and rerun the relevant regression tests before publishing.
