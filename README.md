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

## Usage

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
        case RECEIVE: {
            if (len > MAX_PAYLOAD) return -1;
            char[libwebsockets::LWS_PRE + MAX_PAYLOAD] buf;
            mem::copy((char*)&buf[libwebsockets::LWS_PRE], in_, len);
            libwebsockets::write(wsi, (char*)&buf[libwebsockets::LWS_PRE],
                                 len, libwebsockets::WriteProtocol.TEXT);
        }
        case CLOSED:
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
    libwebsockets::Context* ctx = libwebsockets::create_context(&info);
    if (ctx == null) return 1;
    while (true) libwebsockets::service(ctx, 0);
}
```

### How to run the test suite

From the repository root:

```sh
c3c test libwebsockets-test
```

### Examples

`tools/lwsc3.c3` is a CLI client using `lws::get` that prints the response body to stdout and exits `1` on request error or non-2xx HTTP status:

```sh
c3c build lwsc3
./out/lwsc3 https://example.com/
./out/lwsc3 http://example.com/
```

`examples/echo_server.c3` starts a loopback-only WebSocket echo server on `127.0.0.1:9001`:

```sh
c3c compile-run examples/echo_server.c3 --lib libwebsockets --libdir ..
# test from another terminal, e.g. with websocat:
websocat ws://127.0.0.1:9001 --protocol echo
```

---

## Reference

### `module libwebsockets`

Thin 1:1 extern bindings in `src/libwebsockets.c3i` and `src/context_info.c3` (layout-verified against Homebrew's libwebsockets 5.1.0 on arm64 macOS):

```c3
// Distinct opaque handles
typedef Lws = void;      // alias Wsi
typedef Context = void;  // alias LwsContext
typedef Vhost = void;    // alias LwsVhost

// C struct mirrors (sizes: 56 / 1000 / 288 bytes)
struct Protocols { ... }
struct ContextCreationInfo { ... }
struct ClientConnectInfo { ... }

// Constants, enums, and bitstructs
const int LWS_PRE = 16;
constdef CallbackReason : int { ESTABLISHED, RECEIVE, CLOSED, HTTP, ... }
constdef WriteProtocol : inline int { TEXT, BINARY, HTTP, HTTP_HEADERS, ... }
constdef CloseStatus : int { NORMAL, GOINGAWAY, ABNORMAL, ... }
constdef ServerOptions : inline ulong { DO_SSL_GLOBAL_INIT, SKIP_SERVER_CANONICAL_NAME, ... }
constdef TokenIndex : int { GET_URI, HOST, HTTP_CONTENT_TYPE, ... }
bitstruct ClientSslFlags : int { bool use_ssl : 0; ... }
bitstruct LogLevel : int { bool err : 0; bool warn : 1; bool notice : 2; ... }

// Core functions (mapped via @cname("lws_...") without the lws_ prefix)
fn void context_info_defaults(ContextCreationInfo* info);
extern fn Context* create_context(ContextCreationInfo* info);
extern fn void context_destroy(Context* context);
extern fn int service(Context* context, int timeout_ms);
extern fn void cancel_service(Context* context);
extern fn Lws* client_connect_via_info(ClientConnectInfo* info);
extern fn int write(Lws* wsi, char* buf, sz len, WriteProtocol protocol);
extern fn int callback_on_writable(Lws* wsi);
extern fn void set_log_level(LogLevel level, LogEmitFn log_emit_function);
// Plus vhost, HTTP header/client, framing, timer, peer, URI, and base64 helpers.
```

Constraints:
- Struct field order must match the installed C headers; re-verify sizes/offsets when linking a custom libwebsockets build.
- Buffers passed to `write()` must reserve `LWS_PRE` (16) bytes before the payload.
- `ContextCreationInfo.protocols` arrays must be terminated by an entry with a `null` callback.
- Callbacks run on the service thread; return non-zero to close the connection.
- `service()` ignores `timeout_ms` since libwebsockets 3.2 and blocks until an event arrives; wake it from other threads with `cancel_service()`.

### `module lws`

Synchronous HTTP/HTTPS client in `src/lws.c3`:

```c3
faultdef URL_ERROR, CONNECTION_ERROR, TIMEOUT, TRANSPORT_ERROR;

const uint DEFAULT_TIMEOUT_SECS = 10;
const uint DEFAULT_RETRIES = 2;
const String DEFAULT_USER_AGENT = "lwsc3";

struct Client
{
    uint timeout_secs;  // 0 = DEFAULT_TIMEOUT_SECS
    uint retries;       // 0 = DEFAULT_RETRIES (cannot disable retries via 0)
    String user_agent;  // empty = DEFAULT_USER_AGENT
}

struct Response
{
    int status;
    String headers; // standard headers from RESPONSE_HEADERS as "name: value\r\n"
    String body;
}

fn Response? get(String url);
fn Response? post(String url, String body); // Content-Type: application/octet-stream

fn Response? Client.get(&self, String url);
fn Response? Client.post(&self, String url, String body);

fn bool Response.ok(&self);                 // true for 2xx
fn String Response.header(&self, String name); // ASCII case-insensitive; "" if absent
fn void Response.free(&self);               // idempotent; safe on zero-initialized Response
```

Limits:
- Each request creates and destroys its own libwebsockets context; callers must call `Response.free()`.
- Only `CONNECTION_ERROR` is retried; `TIMEOUT` and `TRANSPORT_ERROR` are not retried.
- `Response.headers` captures only standard headers in `RESPONSE_HEADERS`; custom headers are omitted.
- 3xx redirects are returned as-is; automatic redirect following is not implemented.

---

## Notes

- **Binary size**: `lwsc3` builds with `"opt": "Os"` and `-Wl,-dead_strip` (~380 KB stripped, mostly from `libwebsockets.a`). A custom feature-trimmed libwebsockets build can reduce this further, but requires re-verifying the struct layouts in `src/libwebsockets.c3i`.
- **Linking on macOS**: `libwebsockets.a` is linked statically while OpenSSL (`libssl.dylib`, `libcrypto.dylib`) stays dynamic, matching Homebrew's build.
