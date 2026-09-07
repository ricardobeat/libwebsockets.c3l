module lwsc3;

import libwebsockets;
import std::io;
import libc;
import std::core::mem;
import std::atomic::types;
import std::thread;
import std::time;

// lwsc3 — minimal HTTPS/HTTP client built on the libwebsockets wrapper.
// Usage: lwsc3 <url>     e.g. lwsc3 https://example.com/index.html
// Prints the response body to stdout; exits non-zero on failure.

const int WATCHDOG_SECS = 10;

Atomic{bool} done;
Atomic{bool} failed;

char* g_host;
char* g_path;
int g_port;
bool g_tls;
libwebsockets::Lws* g_wsi;

fn int client_callback(libwebsockets::Lws* wsi, libwebsockets::CallbackReason reason,
                       void* user, void* in_, sz len)
{
    switch (reason)
    {
        // request is sent automatically once the connection is established
        case libwebsockets::CB_RECEIVE_CLIENT_HTTP: {
            // pull the received data so the callback below gets called with it
            char[4096] buf;
            char* p = (char*)&buf[0];
            int n = buf.len;
            if (libwebsockets::lws_http_client_read(wsi, &p, &n) != 0) {
                failed.store(true);
                done.store(true);
            }
        }
        case libwebsockets::CB_RECEIVE_CLIENT_HTTP_READ: {
            libc::fwrite(in_, 1, (usz)len, libc::stdout());
        }
        case libwebsockets::CB_COMPLETED_CLIENT_HTTP: {
            int status = libwebsockets::lws_http_client_http_response(wsi);
            if (status < 200 || status >= 300) {
                io::eprintfn("lwsc3: HTTP status %d", status);
                failed.store(true);
            }
            done.store(true);
            libwebsockets::lws_cancel_service(libwebsockets::lws_get_context(wsi));
        }
        case libwebsockets::CB_CLIENT_CONNECTION_ERROR: {
            io::eprintn("lwsc3: connection error");
            failed.store(true);
            done.store(true);
            libwebsockets::lws_cancel_service(libwebsockets::lws_get_context(wsi));
        }
        // watchdog: abort if the exchange takes longer than WATCHDOG_SECS
        case libwebsockets::CB_TIMER: {
            io::eprintfn("lwsc3: timed out after %d s", WATCHDOG_SECS);
            failed.store(true);
            done.store(true);
            libwebsockets::lws_cancel_service(libwebsockets::lws_get_context(wsi));
            return -1;
        }
        default:
            break;
    }
    return 0;
}

libwebsockets::Protocols[2] client_protocols = {
    { .name = "http", .callback = &client_callback, .per_session_data_size = 0, .rx_buffer_size = 0 },
    { .name = null, .callback = null },
};

fn int main(int argc, char** argv)
{
    if (argc < 2) {
        io::eprintn("usage: lwsc3 <url>");
        return 1;
    }

    usz url_len = libc::strlen((ZString)argv[1]);
    String url = (String)argv[1][..url_len];

    // split scheme://host[:port]/path
    String scheme = "https";
    String rest = url;
    sz? colon_slash = rest.index_of("://");
    if (try sep = colon_slash) {
        scheme = url[..sep - 1];
        rest = url[sep + 3..url.len - 1];
    }
    g_tls = scheme == "https";

    // split host[:port] / path
    String host = rest;
    String path = "/";
    sz? slash = rest.index_of("/");
    if (try s = slash) {
        host = rest[..s - 1];
        path = rest[s..rest.len - 1];
    }
    int port = g_tls ? 443 : 80;
    sz? last_colon = host.index_of_char_from(':', 0);
    if (try c = last_colon) {
        String port_str = host[c + 1..host.len - 1];
        for (usz i = 0; i < port_str.len; i++) {
            char d = port_str[i];
            if (d < '0' || d > '9') {
                io::eprintn("lwsc3: invalid port in URL");
                return 1;
            }
            port = port * 10 + (d - '0');
        }
        host = host[..c - 1];
    }

    // null-terminated copies for the C API
    char[256] host_buf;
    char[2048] path_buf;
    mem::copy(&host_buf[0], (char*)host.ptr, host.len);
    host_buf[host.len] = '\0';
    mem::copy(&path_buf[0], (char*)path.ptr, path.len);
    path_buf[path.len] = '\0';
    g_host = &host_buf[0];
    g_path = &path_buf[0];
    g_port = port;

    libwebsockets::lws_set_log_level(libwebsockets::LLL_ERR | libwebsockets::LLL_WARN, null);

    libwebsockets::ContextCreationInfo info = {};
    libwebsockets::context_info_defaults(&info);
    info.port = libwebsockets::CONTEXT_PORT_NO_LISTEN;
    info.protocols = &client_protocols[0];
    info.options = libwebsockets::SERVER_OPTION_DO_SSL_GLOBAL_INIT;

    libwebsockets::Context* ctx = libwebsockets::lws_create_context(&info);
    if (ctx == null) {
        io::eprintn("lwsc3: failed to create context");
        return 1;
    }

    libwebsockets::ClientConnectInfo ci = {};
    ci.context = ctx;
    ci.address = g_host;
    ci.port = g_port;
    ci.path = g_path;
    ci.host = g_host;
    ci.method = "GET";
    ci.protocol = "http";
    ci.ietf_version_or_minus_one = -1;
    ci.ssl_connection = g_tls ? libwebsockets::LCCSCF_USE_SSL : 0;

    libwebsockets::Lws* wsi = libwebsockets::lws_client_connect_via_info(&ci);
    if (wsi == null) {
        io::eprintfn("lwsc3: failed to connect to %s:%d%s",
                     (String)host_buf[..host.len], g_port, (String)path_buf[..path.len]);
        libwebsockets::lws_context_destroy(ctx);
        return 1;
    }
    g_wsi = wsi;
    libwebsockets::lws_set_timer_usecs(wsi, WATCHDOG_SECS * 1000000);

    while (!done.load()) {
        libwebsockets::lws_service(ctx, 0);
    }

    libwebsockets::lws_context_destroy(ctx);
    libc::fflush(libc::stdout());
    return failed.load() ? 1 : 0;
}
