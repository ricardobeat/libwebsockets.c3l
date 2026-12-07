# libwebsockets.c3

C3 bindings and a synchronous HTTP/HTTPS client for [libwebsockets](https://libwebsockets.org) (C library, version 5.x).
For the raw C API, the [libwebsockets C API documentation](https://libwebsockets.org/lws-api-doc/html/) is the authoritative reference.

---

## Requirements

- **libwebsockets** with headers (e.g., `brew install libwebsockets`).
- **OpenSSL** (e.g., `brew install openssl@3`).
- Platform link configuration in `manifest.json`:
  - `macos-aarch64`: `/opt/homebrew/lib/libwebsockets.a` with `-lssl -lcrypto -framework CoreFoundation -framework SystemConfiguration`.
  - `macos-x64`: `/usr/local/lib/libwebsockets.a` with the same flags.
  - `linux-x64` / `linux-aarch64`: `libwebsockets` with `-lssl -lcrypto`.
  - Adjust `manifest.json` if your installation lives elsewhere.

---

## Reference

### `module libwebsockets`

Thin 1:1 extern bindings for the core C API in `src/libwebsockets.c3i` and `src/context_info.c3`:

- **Opaque handles**: `Lws` (`Wsi`), `Context` (`LwsContext`), `Vhost` (`LwsVhost`).
- **Struct mirrors**: `Protocols`, `ContextCreationInfo`, `ClientConnectInfo` — layout-verified against Homebrew's libwebsockets 5.1.0 on arm64 macOS (sizes: 56 / 1000 / 288 bytes).
- **Constants**: `LWS_PRE`, callback reasons (`CB_*`), write protocols (`WRITE_*`), close statuses (`CLOSE_STATUS_*`), server options (`SERVER_OPTION_*`), client flags (`LCCSCF_*`), log levels (`LLL_*`), and verified header tokens (`WSI_TOKEN_*`).
- **Functions**: contexts and vhosts (`lws_create_context`, `lws_create_vhost`, ...), service loop (`lws_service`, `lws_cancel_service`), I/O (`lws_write`, `lws_callback_on_writable`, ...), client connections (`lws_client_connect_via_info`), HTTP helpers, logging, and base64.
- **`context_info_defaults(ContextCreationInfo* info)`**: calls `_lws_context_info_defaults(info, null)`.

#### Constraints

- Struct field order must match the installed C headers. If linking against a custom build of libwebsockets, re-verify struct sizes and offsets with a C probe.
- Every transmit buffer passed to `lws_write` must reserve `LWS_PRE` (16) bytes before the payload.
- Arrays passed to `ContextCreationInfo.protocols` must be terminated by an entry with a `null` callback.
- Callbacks execute on the service thread; return a non-zero value from a callback to close the connection.
- `lws_service` ignores `timeout_ms` since libwebsockets 3.2 and blocks until an event arrives. In multi-threaded setups, call `lws_cancel_service()` from worker threads to wake the service loop.

### `module lws`

Synchronous HTTP/HTTPS client in `src/lws.c3`.

- **Functions**:
  - `lws::get(String url) -> Response?` — sends a GET request with default `Client` settings.
  - `lws::post(String url, String body) -> Response?` — sends a POST request with `Content-Type: application/octet-stream` and default `Client` settings.
- **`Client` struct**:
  - `timeout_secs` (`uint`): per-request watchdog timeout in seconds (`0` uses `DEFAULT_TIMEOUT_SECS`, 10 s).
  - `retries` (`uint`): connection retries after the initial attempt (`0` uses `DEFAULT_RETRIES`, 2; retries cannot be disabled via `0`).
  - `user_agent` (`String`): `User-Agent` header value (empty uses `DEFAULT_USER_AGENT`, `"lwsc3"`).
  - Methods: `Client.get(String url) -> Response?`, `Client.post(String url, String body) -> Response?`.
- **`Response` struct**:
  - Fields: `int status`, `String headers`, `String body`.
  - `Response.ok() -> bool`: returns `true` for 2xx status codes.
  - `Response.header(String name) -> String`: ASCII case-insensitive lookup; returns `""` if absent or not in `RESPONSE_HEADERS`.
  - `Response.free()`: frees `headers` and `body` and zeroes both slices; safe to call on a zero-initialized `Response` or more than once.
- **Faults**: `URL_ERROR`, `CONNECTION_ERROR`, `TIMEOUT`, `TRANSPORT_ERROR`.
- **Behavior and limits**:
  - Each request creates and destroys its own libwebsockets context. Callers must call `Response.free()` to release response buffers.
  - Only connection failures (`CONNECTION_ERROR`) are retried; `TIMEOUT` and `TRANSPORT_ERROR` are not retried.
  - `Response.headers` captures only the standard headers listed in `RESPONSE_HEADERS`; unknown/custom headers are omitted.
  - 3xx redirects are returned as-is; automatic redirect following is not implemented.

---

## How-to guides

### How to make an HTTP request with `module lws`

For a one-shot GET request with default settings:

```c3
import lws;
import std::io;

lws::Response? r = lws::get("https://example.com/");
if (catch err = r) { io::printfn("request failed: %s", err); return; }
defer r.free();

io::printfn("status=%d ok=%s body=%s", r.status, r.ok(), r.body);
String ct = r.header("Content-Type");
```

To customize timeouts, retries, or `User-Agent`, initialize a `Client`:

```c3
lws::Client c = { .timeout_secs = 20, .retries = 3, .user_agent = "my-app" };
lws::Response? r = c.post("https://example.com/api", "payload");
if (catch err = r) { io::printfn("request failed: %s", err); return; }
defer r.free();
```

### How to write a WebSocket server with `module libwebsockets`

```c3
module myapp;
import libwebsockets;
import std::io;

const sz MAX_PAYLOAD = 2048;

fn int echo_callback(libwebsockets::Lws* wsi, libwebsockets::CallbackReason reason,
                     void* user, void* in_, sz len)
{
    switch (reason) {
        case libwebsockets::CB_RECEIVE: {
            if (len > MAX_PAYLOAD) return -1;
            char[libwebsockets::LWS_PRE + MAX_PAYLOAD] buf;
            mem::copy((char*)&buf[libwebsockets::LWS_PRE], in_, len);
            libwebsockets::lws_write(wsi, (char*)&buf[libwebsockets::LWS_PRE],
                                     len, libwebsockets::WRITE_TEXT);
        }
        case libwebsockets::CB_CLOSED:
            io::printn("client disconnected");
        default:
            break;
    }
    return 0;
}

libwebsockets::Protocols[2] protocols = {
    { .name = "echo", .callback = &echo_callback,
      .per_session_data_size = 0, .rx_buffer_size = MAX_PAYLOAD },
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
    if (ctx == null) return 1;
    while (true) libwebsockets::lws_service(ctx, 0);
}
```

### How to compile against the library

Pass the parent directory containing `libwebsockets.c3l` to `--libdir`:

```sh
c3c compile myapp.c3 --lib libwebsockets --libdir /path/to/parent-dir
```

### How to run the test suite

From the repository root:

```sh
c3c test libwebsockets-test
```

### How to build and run the `lwsc3` CLI

`tools/lwsc3.c3` fetches a URL using `lws::get`, prints the response body to stdout, and exits `1` on request error or non-2xx HTTP status:

```sh
c3c build lwsc3
./out/lwsc3 https://example.com/
./out/lwsc3 http://example.com/
```

### How to run the WebSocket echo example

`examples/echo_server.c3` starts a loopback-only WebSocket echo server on `127.0.0.1:9001`:

```sh
c3c compile-run examples/echo_server.c3 --lib libwebsockets --libdir ..
```

Connect from another terminal (for example, with `websocat`):

```sh
websocat ws://127.0.0.1:9001 --protocol echo
```

---

## Explanation

### About binary size and linking

`lwsc3` builds with `"opt": "Os"` and `-Wl,-dead_strip` (yielding ~380 KB after `strip`, down from ~1 MB at default optimization). Most of the remaining size comes from `libwebsockets.a` itself, which pulls in roughly 98 of ~125 archive members even for a minimal client. Building a custom, feature-trimmed libwebsockets (disabling secure streams, HTTP/3, image decoders, etc.) can reduce the C footprint by ~30%, at the cost of re-probing the C3 struct mirrors in `src/libwebsockets.c3i` whenever conditional fields change.

On macOS, `libwebsockets.a` is linked statically while OpenSSL (`libssl.dylib`, `libcrypto.dylib`) remains dynamically linked, matching how Homebrew builds `libwebsockets`.
