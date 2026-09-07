module libwebsockets_test_common;

import libwebsockets;
import std::io;
import std::net::tcp;
import std::thread;
import std::time;
import std::atomic;

// Set by the worker thread when it has finished its exchange, so the lws
// service loop knows it can wind down.
Atomic{bool} client_done;

struct Server
{
    libwebsockets::Context* ctx;
    int port;
}

Protocols[2] server_protocols;

fn Server start_server(char* name, libwebsockets::CallbackFn callback,
                       sz per_session_data_size, sz rx_buffer_size)
{
    server_protocols[0] = {
        .name = "http",   // lws routes plain HTTP requests to the protocol named "http"
        .callback = callback,
        .per_session_data_size = per_session_data_size,
        .rx_buffer_size = rx_buffer_size,
    };
    server_protocols[1] = { .name = null, .callback = null };

    libwebsockets::ContextCreationInfo info = {};
    libwebsockets::context_info_defaults(&info);
    info.port = 0;              // kernel picks an ephemeral port
    info.iface = "127.0.0.1";   // loopback only, never an external interface
    info.protocols = &server_protocols[0];
    info.vhost_name = name;
    info.options = libwebsockets::SERVER_OPTION_SKIP_SERVER_CANONICAL_NAME;

    libwebsockets::Context* ctx = libwebsockets::lws_create_context(&info);
    if (ctx == null) { unreachable("lws_create_context failed"); }
    libwebsockets::Vhost* vh = libwebsockets::lws_get_vhost_by_name(ctx, name);
    if (vh == null) { unreachable("default vhost missing"); }
    int port = libwebsockets::lws_get_vhost_listen_port(vh);
    if (port <= 0) { unreachable("could not determine listen port"); }
    return { .ctx = ctx, .port = port };
}

fn void stop_server(Server* server)
{
    libwebsockets::lws_context_destroy(server.ctx);
    server.ctx = null;
}

// Drive the event loop until the worker thread marks itself done.
// lws_service sleeps until an event is queued (its timeout_ms is ignored
// since lws 3.2); the worker calls lws_cancel_service when finished, so
// this loop cannot oversleep. Cap the iterations as belt-and-braces.
fn void run_until_client_done(Server* server, int max_iterations)
{
    client_done.store(false);
    for (int i = 0; i < max_iterations && !client_done.load(); i++) {
        libwebsockets::lws_service(server.ctx, 0);
    }
    client_done.store(true);
}

// ---- WebSocket echo callback (shared by WS tests) ----

const int TX_BUF_SIZE = libwebsockets::LWS_PRE + 4096;

fn int echo_ws_callback(libwebsockets::Lws* wsi, libwebsockets::CallbackReason reason,
                        void* user, void* in_, sz len)
{
    switch (reason)
    {
        case libwebsockets::CB_RECEIVE: {
            char[TX_BUF_SIZE] buf;
            mem::copy((char*)&buf[0] + libwebsockets::LWS_PRE, in_, len);
            libwebsockets::lws_write(wsi, (char*)&buf[0] + libwebsockets::LWS_PRE,
                                     len, libwebsockets::WRITE_TEXT);
        }
        default:
            break;
    }
    return 0;
}

// ---- raw HTTP client (loopback only) ----
//
// Worker-thread design. The worker performs no allocations through the
// shared (tracking) allocator: its temp pool is backed by LIBC_ALLOCATOR
// (plain malloc, thread-safe). Every socket operation is time-bounded
// (10 s total exchange), so a stuck server can never hang the suite.

const long CLIENT_TIMEOUT_MS = 10000;

struct HttpClientJob
{
    libwebsockets::Context* ctx;
    int port;
    char[1024] request;
    sz request_len;
    char[16384] response;
    sz response_len;
    sz head_end;
    int status;
    bool failed;
    int stage;
}

fn int http_job_thread(void* arg)
{
    // Backed arena from plain malloc: scoped, mark/reset memory that never
    // touches the shared (tracking) allocator. The temp pool rides on top.
    BackedArenaAllocator* arena = allocators::new_backed_allocator(1 << 20, &std::core::mem::allocators::LIBC_ALLOCATOR)!!;
    defer arena.destroy();
    @pool_init((Allocator)arena, 1 << 20)
    {
        http_job_inner((HttpClientJob*)arg);
    };
    return 0;
}

fn void http_job_inner(HttpClientJob* job)
{
    // 3 connection attempts max, 500ms apart, 200ms connect timeout each.
    TcpSocket sock;
    bool connected = false;
    for (int attempt = 0; attempt < 3; attempt++)
    {
        TcpSocket? s = tcp::connect("127.0.0.1", job.port, time::ms(200));
        if (catch err = s) {
            thread::sleep_ms(500)!!;
            continue;
        }
        sock = s;
        connected = true;
        break;
    }
    if (!connected) {
        job.failed = true;
        job.stage = 1;
        finish_job(job);
        return;
    }

    if (catch err = sock.write(job.request[..job.request_len])) { job.failed = true; job.stage = 2; }

    // bounded exchange: poll the socket, never block longer than the deadline
    time::Time start = time::now();
    while (!job.failed && job.response_len < job.response.len)
    {
        long elapsed_ms = time::now().diff_us(start).to_ms();
        if (elapsed_ms > CLIENT_TIMEOUT_MS) { job.failed = true; job.stage = 3; break; }

        Poll[1] polls = { { .socket = sock.sock, .events = PollSubscribe.ANY_READ, .revents = (PollEvent)0 } };
        ulong? ready = net::poll(polls[..], time::ms(CLIENT_TIMEOUT_MS - elapsed_ms));
        ulong r = ready ?? 0;
        if (r == 0) { job.failed = true; job.stage = 4; break; }

        sz? n = sock.read(job.response[job.response_len..]);
        if (catch err = n) break;   // treat errors as EOF
        if (n == 0) break;
        job.response_len += n;
    }
    if (catch err = sock.close()) { }

    job.parse();
    if (job.head_end == 0) job.stage = 5;
    finish_job(job);
}

fn void finish_job(HttpClientJob* job)
{
    libwebsockets::lws_cancel_service(job.ctx);
    client_done.store(true);
}

// locate the header/body split and parse the status line
fn void HttpClientJob.parse(&self)
{
    if (self.response_len == 0) { self.failed = true; return; }
    String all = (String)self.response[..self.response_len];
    sz? sep = all.index_of("\r\n\r\n");
    if (catch err = sep) {
        self.failed = true;
        return;
    }
    self.head_end = sep;
    String head = (String)self.response[..self.head_end];
    for (sz i = 8; i < head.len; i++) {
        if (head[i] == ' ') {
            for (sz j = i + 1; j < head.len && head[j] >= '0' && head[j] <= '9'; j++) {
                self.status = self.status * 10 + (head[j] - '0');
            }
            break;
        }
    }
}

// Result views into the job buffer; valid while the job buffer is alive.
struct HttpResult
{
    int status;
    String headers;
    String body;
    bool failed;
}

fn HttpResult HttpClientJob.result(&self)
{
    String headers = (String){};
    String body = (String){};
    if (self.head_end > 0 && !self.failed) {
        headers = (String)self.response[..self.head_end - 1];
        if (self.response_len > self.head_end + 4) {
            body = (String)self.response[self.head_end + 4..self.response_len - 1];
        }
    }
    return { .status = self.status, .headers = headers, .body = body, .failed = self.failed };
}

fn void HttpClientJob.fill_get(&self, int port, String path)
{
    @pool()
    {
        String req = string::tformat("GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n",
                                     path, port);
        sz n = req.len < self.request.len ? req.len : self.request.len;
        mem::copy(&self.request[0], (char*)req.ptr, n);
        self.request_len = n;
    };
}
