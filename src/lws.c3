module lws;

import libwebsockets;
import std::core::mem;
import std::atomic;

// Synchronous HTTP/HTTPS client built on libwebsockets.
//
// Example:
//
//   lws::Response? r = lws::get("https://example.com/");
//   if (catch err = r) { io::printfn("failed: %s", err); return; }
//   defer r.free();
//   io::printfn("status=%d body=%s", r.status, r.body);
//
// Each request creates and destroys its own libwebsockets context, connection,
// event loop, and watchdog timer. Callers must call Response.free() to release
// response buffers.

faultdef URL_ERROR, CONNECTION_ERROR, TIMEOUT, TRANSPORT_ERROR;

const uint DEFAULT_TIMEOUT_SECS = 10;
const uint DEFAULT_RETRIES = 2;
const String DEFAULT_USER_AGENT = "lwsc3";

// ---------------- public types ----------------

struct Response
{
    int status;     // HTTP status code (0 on a zero-initialized Response)
    String headers; // Captured headers from RESPONSE_HEADERS as "name: value\r\n" lines; custom headers are omitted
    String body;    // Raw response payload
}

// Returns true for 2xx status codes.
fn bool Response.ok(&self) => self.status >= 200 && self.status < 300;

// Frees the headers and body buffers and zeroes them. Safe to call on a
// zero-initialized Response or more than once on the same value.
fn void Response.free(&self)
{
    mem::free((void*)self.headers.ptr);
    mem::free((void*)self.body.ptr);
    self.headers = {};
    self.body = {};
}

// Returns the value of the named response header (ASCII case-insensitive),
// or "" if the header is absent or not in RESPONSE_HEADERS.
fn String Response.header(&self, String name)
{
    String out = {};
    char* p = self.headers.ptr;
    sz i = 0;
    while (i < self.headers.len)
    {
        sz col = i;
        while (col < self.headers.len && p[col] != ':') col++;
        if (col >= self.headers.len) break;
        if (name.len == col - i && _ieq(name, (String)p[i..col - 1]))
        {
            sz v = col + 1;
            while (v < self.headers.len && p[v] == ' ') v++;
            sz e = v;
            while (e < self.headers.len && p[e] != '\r' && p[e] != '\n') e++;
            if (e > v) out = (String)p[v..e - 1];
            break;
        }
        while (i < self.headers.len && p[i] != '\n') i++;
        i++;
    }
    return out;
}

// Per-request client configuration. Zero-valued fields use the DEFAULT_*
// constants; because 0 selects DEFAULT_RETRIES, retries cannot be disabled.
struct Client
{
    uint timeout_secs;  // Per-request watchdog timeout in seconds (0 = DEFAULT_TIMEOUT_SECS)
    uint retries;       // Connection retries after initial attempt (0 = DEFAULT_RETRIES)
    String user_agent;  // User-Agent header value (empty = DEFAULT_USER_AGENT)
}

// Sends a GET request to url.
// Faults: URL_ERROR, CONNECTION_ERROR, TIMEOUT, TRANSPORT_ERROR.
fn Response? Client.get(&self, String url) => _request(self, _Method.GET, url, "");

// Sends a POST request to url with body as Content-Type: application/octet-stream.
// Faults: URL_ERROR, CONNECTION_ERROR, TIMEOUT, TRANSPORT_ERROR.
fn Response? Client.post(&self, String url, String body) => _request(self, _Method.POST, url, body);

// Sends a GET request using default Client settings.
// Faults: URL_ERROR, CONNECTION_ERROR, TIMEOUT, TRANSPORT_ERROR.
fn Response? get(String url)
{
    Client c = {};
    return c.get(url);
}

// Sends a POST request using default Client settings.
// Faults: URL_ERROR, CONNECTION_ERROR, TIMEOUT, TRANSPORT_ERROR.
fn Response? post(String url, String body)
{
    Client c = {};
    return c.post(url, body);
}

// ---------------- internals ----------------

enum _Method : int { GET, POST }
enum _FailKind : int { NONE, CONN, TIMEOUT, TRANSPORT }

// Growable byte buffer; the backing allocation is owned by this struct.
struct _Buf
{
    char[] data;
    sz len;
}

const sz INITIAL_CAP = 4096;

fn bool _buf_append(_Buf* b, void* src, sz n)
{
    if (b.len + n > b.data.len)
    {
        sz cap = b.data.len == 0 ? INITIAL_CAP : b.data.len;
        while (cap < b.len + n) cap *= 2;
        char[] nd = mem::alloc_array(char, cap);
        if (b.len > 0) mem::copy((void*)nd.ptr, (void*)b.data.ptr, b.len);
        mem::free((void*)b.data.ptr);
        b.data = nd;
    }
    mem::copy((void*)b.data.ptr + b.len, src, n);
    b.len += n;
    return true;
}

// Per-request state; lives on the caller's stack for the duration of the
// exchange and is handed to lws as the per-connection user data.
struct _Request
{
    Client cfg;
    _Method method;
    String body;
    char* host;   // NUL-terminated; owned by the caller's frame
    char* path;   // NUL-terminated; owned by the caller's frame
    int port;
    bool tls;
    int status;
    _Buf headers;
    _Buf body_buf;
    sz sent;
    _FailKind fault_kind;
    bool failed;
    bool done;
}

const int HEADER_BUF = 1024;
const int READ_CHUNK = 4096;
const int POST_CHUNK = 4096;

// Response headers lws parses into its token table (probe-verified for
// this build). Custom/unknown headers are not captured.
struct HeaderToken
{
    String name;
    int token;
}

const HeaderToken[23] RESPONSE_HEADERS = {
    { "cache-control",       libwebsockets::WSI_TOKEN_HTTP_CACHE_CONTROL },
    { "content-length",      libwebsockets::WSI_TOKEN_HTTP_CONTENT_LENGTH },
    { "content-type",        libwebsockets::WSI_TOKEN_HTTP_CONTENT_TYPE },
    { "date",                libwebsockets::WSI_TOKEN_HTTP_DATE },
    { "accept-ranges",       libwebsockets::WSI_TOKEN_HTTP_ACCEPT_RANGES },
    { "age",                 libwebsockets::WSI_TOKEN_HTTP_AGE },
    { "allow",               libwebsockets::WSI_TOKEN_HTTP_ALLOW },
    { "content-disposition", libwebsockets::WSI_TOKEN_HTTP_CONTENT_DISPOSITION },
    { "content-encoding",    libwebsockets::WSI_TOKEN_HTTP_CONTENT_ENCODING },
    { "content-language",    libwebsockets::WSI_TOKEN_HTTP_CONTENT_LANGUAGE },
    { "content-location",    libwebsockets::WSI_TOKEN_HTTP_CONTENT_LOCATION },
    { "content-range",       libwebsockets::WSI_TOKEN_HTTP_CONTENT_RANGE },
    { "etag",                libwebsockets::WSI_TOKEN_HTTP_ETAG },
    { "expires",             libwebsockets::WSI_TOKEN_HTTP_EXPIRES },
    { "last-modified",       libwebsockets::WSI_TOKEN_HTTP_LAST_MODIFIED },
    { "link",                libwebsockets::WSI_TOKEN_HTTP_LINK },
    { "location",            libwebsockets::WSI_TOKEN_HTTP_LOCATION },
    { "refresh",             libwebsockets::WSI_TOKEN_HTTP_REFRESH },
    { "retry-after",         libwebsockets::WSI_TOKEN_HTTP_RETRY_AFTER },
    { "server",              libwebsockets::WSI_TOKEN_HTTP_SERVER },
    { "set-cookie",          libwebsockets::WSI_TOKEN_HTTP_SET_COOKIE },
    { "vary",                libwebsockets::WSI_TOKEN_HTTP_VARY },
    { "www-authenticate",    libwebsockets::WSI_TOKEN_HTTP_WWW_AUTHENTICATE },
};

libwebsockets::Protocols[2] client_protocols = {
    { .name = "http", .callback = &_client_callback, .per_session_data_size = 0, .rx_buffer_size = 0 },
    { .name = null, .callback = null },
};

Atomic{bool} log_level_set;

fn void _set_log_level()
{
    if (log_level_set.load()) return;
    libwebsockets::lws_set_log_level(libwebsockets::LLL_ERR | libwebsockets::LLL_WARN, null);
    log_level_set.store(true);
}

fn void _fail(_Request* req, _FailKind kind)
{
    if (!req.failed) {
        req.failed = true;
        req.fault_kind = kind;
    }
}

// Returns true if a and b are equal under ASCII case-folding.
fn bool _ieq(String a, String b)
{
    if (a.len != b.len) return false;
    for (usz i = 0; i < a.len; i++)
    {
        char x = a.ptr[i];
        char y = b.ptr[i];
        if (x >= 'A' && x <= 'Z') x = (char)(x + 32);
        if (y >= 'A' && y <= 'Z') y = (char)(y + 32);
        if (x != y) return false;
    }
    return true;
}

// Formats v as unsigned decimal into out (not NUL-terminated); returns bytes written.
fn sz _utoa(usz v, char* out, sz cap)
{
    char[20] rev;
    sz n = 0;
    if (v == 0) rev[n++] = '0';
    while (v > 0)
    {
        rev[n++] = (char)('0' + (v % 10));
        v /= 10;
    }
    if (n >= cap) n = cap - 1;
    for (sz i = 0; i < n; i++) out[i] = rev[n - 1 - i];
    return n;
}

fn String _to_string(char[] data, sz len)
{
    String out = {};
    if (len > 0) out = (String)data[..len - 1];
    return out;
}

fn void _capture_headers(_Request* req, libwebsockets::Lws* wsi)
{
    char[HEADER_BUF] buf;
    foreach (h : RESPONSE_HEADERS)
    {
        int total = libwebsockets::lws_hdr_total_length(wsi, h.token);
        if (total <= 0) continue;
        int n = total < (int)buf.len ? total : (int)buf.len - 1;
        int got = libwebsockets::lws_hdr_copy(wsi, (char*)&buf[0], n + 1, h.token);
        if (got <= 0) continue;
        if (!_buf_append(&req.headers, (void*)h.name.ptr, h.name.len)) break;
        if (!_buf_append(&req.headers, (void*)": ", 2)) break;
        if (!_buf_append(&req.headers, (void*)&buf[0], (sz)got)) break;
        if (!_buf_append(&req.headers, (void*)"\r\n", 2)) break;
    }
}

fn int _client_callback(libwebsockets::Lws* wsi, libwebsockets::CallbackReason reason,
                        void* user, void* in_, sz len)
{
    _Request* req = (_Request*)user;
    if (req == null) return 0;

    switch (reason)
    {
        case libwebsockets::CB_ESTABLISHED_CLIENT_HTTP: {
            // Response headers and status are only valid during this callback;
            // lws frees its header storage once the connection is established.
            req.status = libwebsockets::lws_http_client_http_response(wsi);
            _capture_headers(req, wsi);
        }
        case libwebsockets::CB_RECEIVE_CLIENT_HTTP: {
            char[READ_CHUNK] buf;
            char* p = (char*)&buf[0];
            int n = buf.len;
            if (libwebsockets::lws_http_client_read(wsi, &p, &n) != 0) {
                _fail(req, _FailKind.TRANSPORT);
                req.done = true;
                libwebsockets::lws_cancel_service(libwebsockets::lws_get_context(wsi));
            }
        }
        case libwebsockets::CB_RECEIVE_CLIENT_HTTP_READ: {
            if (!_buf_append(&req.body_buf, in_, (sz)len)) {
                _fail(req, _FailKind.TRANSPORT);
                req.done = true;
                libwebsockets::lws_cancel_service(libwebsockets::lws_get_context(wsi));
                return -1;
            }
        }
        case libwebsockets::CB_COMPLETED_CLIENT_HTTP: {
            int status = libwebsockets::lws_http_client_http_response(wsi);
            if (status == 0) {
                _fail(req, _FailKind.TRANSPORT);
            } else {
                req.status = status;
            }
            req.done = true;
            libwebsockets::lws_cancel_service(libwebsockets::lws_get_context(wsi));
        }
        case libwebsockets::CB_CLIENT_CONNECTION_ERROR: {
            _fail(req, _FailKind.CONN);
            req.done = true;
            libwebsockets::lws_cancel_service(libwebsockets::lws_get_context(wsi));
        }
        case libwebsockets::CB_TIMER: {
            _fail(req, _FailKind.TIMEOUT);
            req.done = true;
            libwebsockets::lws_cancel_service(libwebsockets::lws_get_context(wsi));
            return -1;
        }
        case libwebsockets::CB_CLIENT_APPEND_HANDSHAKE_HEADER: {
            char** p = (char**)in_;
            char* end = *p + len;
            if (req.method == _Method.POST)
            {
                char[20] digits;
                sz n = _utoa((usz)req.body.len, (char*)&digits[0], digits.len);
                if (libwebsockets::lws_add_http_header_by_name(wsi, "content-length:",
                        (char*)&digits[0], (int)n, p, end) != 0) return -1;
                if (libwebsockets::lws_add_http_header_by_name(wsi, "content-type:",
                        "application/octet-stream", 24, p, end) != 0) return -1;
                libwebsockets::lws_client_http_body_pending(wsi, 1);
                libwebsockets::lws_callback_on_writable(wsi);
            }
            if (req.cfg.user_agent.len > 0)
            {
                if (libwebsockets::lws_add_http_header_by_name(wsi, "user-agent:",
                        (char*)req.cfg.user_agent.ptr, (int)req.cfg.user_agent.len, p, end) != 0) return -1;
            }
        }
        case libwebsockets::CB_CLIENT_HTTP_WRITEABLE: {
            if (req.method == _Method.POST)
            {
                sz remaining = req.body.len - req.sent;
                if (remaining > 0)
                {
                    sz chunk = remaining < POST_CHUNK ? remaining : POST_CHUNK;
                    char[libwebsockets::LWS_PRE + POST_CHUNK] buf;
                    mem::copy((char*)&buf[0] + libwebsockets::LWS_PRE,
                              (char*)req.body.ptr + req.sent, chunk);
                    if (libwebsockets::lws_write(wsi, (char*)&buf[0] + libwebsockets::LWS_PRE,
                                                 chunk, libwebsockets::WRITE_HTTP) < 0) return -1;
                    req.sent += chunk;
                    libwebsockets::lws_callback_on_writable(wsi);
                }
                else
                {
                    libwebsockets::lws_client_http_body_pending(wsi, 0);
                }
            }
        }
        default:
            break;
    }
    return 0;
}

fn libwebsockets::Context* _create_ctx()
{
    libwebsockets::ContextCreationInfo info = {};
    libwebsockets::context_info_defaults(&info);
    info.port = libwebsockets::CONTEXT_PORT_NO_LISTEN;
    info.protocols = &client_protocols[0];
    info.options = libwebsockets::SERVER_OPTION_DO_SSL_GLOBAL_INIT;
    return libwebsockets::lws_create_context(&info);
}

fn libwebsockets::Lws* _connect(libwebsockets::Context* ctx, _Request* req)
{
    libwebsockets::ClientConnectInfo ci = {};
    ci.context = ctx;
    ci.address = req.host;
    ci.port = req.port;
    ci.path = req.path;
    ci.host = req.host;
    ci.method = req.method == _Method.POST ? "POST" : "GET";
    ci.protocol = "http";
    ci.ietf_version_or_minus_one = -1;
    ci.ssl_connection = req.tls ? libwebsockets::LCCSCF_USE_SSL : 0;
    ci.userdata = req;
    return libwebsockets::lws_client_connect_via_info(&ci);
}

fn Response? _request(Client* client, _Method method, String url, String body)
{
    // ---- split scheme://host[:port]/path ----
    String scheme = "http";
    String rest = url;
    sz? sep = url.index_of("://");
    if (try s = sep)
    {
        if (s == 0 || s + 3 >= url.len) return URL_ERROR~;
        scheme = url[..s - 1];
        rest = url[s + 3..url.len - 1];
    }
    bool tls = scheme == "https";
    if (scheme != "http" && scheme != "https") return URL_ERROR~;

    String host = rest;
    String path = "/";
    sz? slash = rest.index_of("/");
    if (try s = slash)
    {
        if (s == 0) return URL_ERROR~;
        host = rest[..s - 1];
        path = rest[s..rest.len - 1];
    }
    int port = tls ? 443 : 80;
    sz? colon = host.index_of_char_from(':', 0);
    if (try c = colon)
    {
        if (c == 0 || c + 1 >= host.len) return URL_ERROR~;
        String port_str = host[c + 1..host.len - 1];
        port = 0;
        for (usz i = 0; i < port_str.len; i++)
        {
            char d = port_str[i];
            if (d < '0' || d > '9') return URL_ERROR~;
            port = port * 10 + (d - '0');
            if (port > 65535) return URL_ERROR~;
        }
        if (port <= 0) return URL_ERROR~;
        host = host[..c - 1];
    }
    if (host.len == 0) return URL_ERROR~;

    // ---- NUL-terminated copies for the C API ----
    char[_HOST_MAX] host_buf;
    if (host.len + 1 > (sz)host_buf.len) return URL_ERROR~;
    mem::copy(&host_buf[0], (char*)host.ptr, host.len);
    host_buf[host.len] = '\0';

    char[4096] path_buf;
    if (path.len + 1 > (sz)path_buf.len) return URL_ERROR~;
    mem::copy(&path_buf[0], (char*)path.ptr, path.len);
    path_buf[path.len] = '\0';

    // ---- config defaults ----
    Client cfg = *client;
    if (cfg.timeout_secs == 0) cfg.timeout_secs = DEFAULT_TIMEOUT_SECS;
    if (cfg.retries == 0) cfg.retries = DEFAULT_RETRIES;
    if (cfg.user_agent.len == 0) cfg.user_agent = DEFAULT_USER_AGENT;

    _Request req = {
        .cfg = cfg,
        .method = method,
        .body = body,
        .host = &host_buf[0],
        .path = &path_buf[0],
        .port = port,
        .tls = tls,
    };

    _set_log_level();

    uint attempts = cfg.retries + 1;
    for (uint attempt = 0; attempt < attempts; attempt++)
    {
        req.done = false;
        req.failed = false;
        req.fault_kind = _FailKind.NONE;
        req.status = 0;
        req.sent = 0;
        req.headers.len = 0;
        req.body_buf.len = 0;

        libwebsockets::Context* ctx = _create_ctx();
        if (ctx == null)
        {
            _fail(&req, _FailKind.CONN);
        }
        else
        {
            libwebsockets::Lws* wsi = _connect(ctx, &req);
            if (wsi == null)
            {
                libwebsockets::lws_context_destroy(ctx);
                _fail(&req, _FailKind.CONN);
            }
            else
            {
                libwebsockets::lws_set_timer_usecs(wsi, (long)cfg.timeout_secs * 1000000L);
                while (!req.done)
                {
                    libwebsockets::lws_service(ctx, 0);
                }
                libwebsockets::lws_context_destroy(ctx);
            }
        }
        if (!req.failed) break;
        // Retry only _FailKind.CONN failures; TIMEOUT and TRANSPORT faults are
        // not retried. Each attempt gets the full watchdog timeout.
        if (req.fault_kind != _FailKind.CONN) break;
    }

    if (req.failed)
    {
        mem::free((void*)req.headers.data.ptr);
        mem::free((void*)req.body_buf.data.ptr);
        switch (req.fault_kind)
        {
            case _FailKind.CONN:    return CONNECTION_ERROR~;
            case _FailKind.TIMEOUT: return TIMEOUT~;
            default:                return TRANSPORT_ERROR~;
        }
    }

    if (req.headers.len == 0) mem::free((void*)req.headers.data.ptr);
    if (req.body_buf.len == 0) mem::free((void*)req.body_buf.data.ptr);

    Response resp = {
        .status = req.status,
        .headers = _to_string(req.headers.data, req.headers.len),
        .body = _to_string(req.body_buf.data, req.body_buf.len),
    };
    return resp;
}

const int _HOST_MAX = 256;