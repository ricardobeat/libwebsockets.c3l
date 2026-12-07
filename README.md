# libwebsockets.c3

C3 language wrapper around [libwebsockets](https://libwebsockets.org) (C library, version 5.x).
Thin, 1:1 extern bindings: the [C API docs](https://libwebsockets.org/lws-api-doc/html/) remain the reference.

## What's provided

- `module libwebsockets` with extern declarations for the core API:
  contexts/vhosts (`lws_create_context`, `lws_create_vhost`, ...),
  service loop (`lws_service`), websocket I/O (`lws_write`,
  `lws_callback_on_writable`, ...), client connections
  (`lws_client_connect_via_info`), HTTP helpers, logging, base64, misc.
- Struct mirrors of `lws_protocols`, `lws_context_creation_info`,
  `lws_client_connect_info` with layout verified against the installed C
  library (sizes 56 / 1000 / 288 bytes on arm64 macOS, libwebsockets 5.1.0).
- Constants as module consts: callback reasons (`CB_*`), write protocols
  (`WRITE_*`), close statuses (`CLOSE_STATUS_*`), server options
  (`SERVER_OPTION_*`), client flags (`LCCSCF_*`), log levels (`LLL_*`).
- `context_info_defaults(&info)` — safe wrapper around
  `lws_context_info_defaults` that passes the `ssp` argument as `null`.
- `module lws` — a small synchronous HTTP/HTTPS client with a
  requests/httpx-style API (`lws::get`, `lws::post`, `lws::Client`,
  `lws::Response`), described below.

Opaque C handles (`lws`, `lws_context`, `lws_vhost`) are exposed as the
aliases `Lws`, `Context` and `Vhost`.

## Requirements

- A libwebsockets installation with its headers (e.g. `brew install libwebsockets`).
- OpenSSL (libwebsockets links against it): `brew install openssl@3`.
- The manifest links the static archive `/opt/homebrew/lib/libwebsockets.a`
  on macOS and plain `libwebsockets` on Linux, with `-lssl -lcrypto`.
  Adjust `manifest.json` if your installation lives elsewhere.

## Usage

```c3
module myapp;
import libwebsockets;
import std::io;

fn int echo_callback(libwebsockets::Lws* wsi, libwebsockets::CallbackReason reason,
                     void* user, void* in_, sz len)
{
    switch (reason) {
        case libwebsockets::CB_RECEIVE: {
            // every tx buffer needs LWS_PRE bytes of headroom
            char[libwebsockets::LWS_PRE + 1024] buf;
            mem::copy((char*)&buf[libwebsockets::LWS_PRE], in_, len);
            libwebsockets::lws_write(wsi, (char*)&buf[libwebsockets::LWS_PRE],
                                     len, libwebsockets::WRITE_TEXT);
        }
        case libwebsockets::CB_CLOSED: io::printn("client gone");
        default: break;
    }
    return 0;
}

libwebsockets::Protocols[2] protocols = {
    { .name = "echo", .callback = &echo_callback,
      .per_session_data_size = 0, .rx_buffer_size = 2048 },
    { .name = null, .callback = null },
};

fn int main()
{
    libwebsockets::ContextCreationInfo info = {};
    libwebsockets::context_info_defaults(&info);
    info.port = 9001;
    info.iface = "127.0.0.1";
    info.protocols = &protocols[0];
    libwebsockets::Context* ctx = libwebsockets::lws_create_context(&info);
    while (true) libwebsockets::lws_service(ctx, 50);
}
```

Build an app against the library:

```sh
c3c compile myapp.c3 --lib libwebsockets --libdir /path/to/libwebsockets.c3l
```

Run the library's unit tests (wrapper smoke tests plus `lws::` integration
tests against a loopback server: GET/POST round-trips, connection errors,
and timeout) from the repo root:

```sh
c3c test libwebsockets-test
```

## Binary size

`lwsc3` builds with size optimizations: `"opt": "Os"` codegen plus
`-Wl,-dead_strip` and a final `strip`, yielding ~380 KB (down from ~1 MB
with default settings). libwebsockets is huge (98 of ~125 archive members
get pulled in even for a plain client), so most of the remainder is the
library itself. Building a custom feature-minimal libwebsockets
(`LWS_WITH_SECURE_STREAMS=OFF`, `LWS_WITH_HTTP3=OFF`, `LWS_WITH_UPNG=OFF`,
`LWS_WITH_JPEG=OFF`, `LWS_WITH_LHP=OFF`, `LWS_WITH_STUB=OFF`, ...) can cut
the C side by a further ~30%, but the C3 struct mirrors in
`src/libwebsockets.c3i` are layout-verified against the homebrew build and
would need re-probing, so that trade-off is left to the reader.

## HTTP client API (`module lws`)

`src/lws.c3` wraps the raw client plumbing (context, connection, event
loop, watchdog, header/body capture) into a small requests-style API. A
one-shot request is a single call:

```c3
import lws;

lws::Response? r = lws::get("https://example.com/");
if (catch err = r) { io::printfn("request failed: %s", err); return; }
defer r.free();                                  // released on every exit path

io::printfn("status=%d body=%s", r.status, r.body);   // r.ok() for 2xx
String ct = r.header("Content-Type");                 // "" if absent
```

For options, configure a `Client` (zero values are sensible defaults):

```c3
lws::Client c = { .timeout_secs = 20, .retries = 3, .user_agent = "my-app" };
lws::Response? r = c.post("https://example.com/api", "payload");
```

Guarantees and limits:

- Every request is bounded: a watchdog timer aborts after `timeout_secs`
  (default 10 s) with `TIMEOUT`; connection failures retry up to
  `retries` times (default 2) with `CONNECTION_ERROR`. Faults:
  `URL_ERROR`, `CONNECTION_ERROR`, `TIMEOUT`, `TRANSPORT_ERROR`.
- Lifecycle is internal: each call creates and destroys its own lws
  context. The only bookkeeping is releasing the response with
  `Response.free()` (`defer r.free();` works nicely).
- `Response.headers` captures the standard headers lws parses into its
  token table (about two dozen: content-type, content-length, date,
  location, server, set-cookie, ...). Unknown/custom `x-*` headers are
  not exposed by libwebsockets' client API.
- Redirects are returned as their 3xx status; automatic following is not
  implemented yet.

## lwsc3 — demo client

`tools/lwsc3.c3` is a ~30-line CLI: parse `argv`, call `lws::get`, print
the body, exit non-zero on failure. It uses the API's defaults (10 s
watchdog, up to 3 attempts):

```sh
c3c build lwsc3
./lwsc3 https://example.com/          # prints the body
./lwsc3 http://example.com/           # plain http works too
```

## Example

A working WebSocket echo server (binds loopback only) lives in
`examples/echo_server.c3`:

```sh
c3c compile-run examples/echo_server.c3 --lib libwebsockets --libdir ..
# test from another terminal, e.g. with websocat:
#   websocat ws://127.0.0.1:9001 --protocol echo
```

## Notes and gotchas

- Struct field order must match the C headers exactly; the C library has
  build-dependent conditional fields. The mirrors here match the stock
  homebrew build (`brew install libwebsockets`). If you link against a
  differently-configured build, re-check sizes with a C `offsetof` probe.
- lws requires `LWS_PRE` (16) spare bytes before the payload in every
  buffer passed to `lws_write` / `lws_write`-family functions.
- The protocol array passed to `info.protocols` must be terminated by an
  entry with a `null` callback.
- Callbacks run on the lws service thread; return non-zero from a callback
  to close the connection.
- `lws_service` ignores its `timeout_ms` argument since lws 3.2 and sleeps
  until an event is queued. In multi-threaded setups, other threads must
  wake the service loop with `lws_cancel_service()` when they produce no
  further events (the test suite does exactly this).
- The static archive is linked in full-symbol resolution mode, but OpenSSL
  stays dynamic (it links `libssl.dylib`/`libcrypto.dylib`) since homebrew's
  libwebsockets was built against dynamic OpenSSL.
