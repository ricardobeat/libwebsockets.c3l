module libwebsockets_test_lwsapi;

import lws;
import libwebsockets;
import libwebsockets_test_common;
import std::core::mem;
import std::core::string;
import std::io;
import std::thread;

// Integration tests for the lws:: client API against a loopback libwebsockets
// server. Every exchange is time-bounded: the client applies a short watchdog
// timeout, the server event loop is capped, and refused-connection tests are
// immediate.

// ---- server-side configuration and request capture (main thread) ----

int g_response_status = 200;
char[512] g_response_body;
sz g_response_body_len;
bool g_silent;          // never answer: forces the client watchdog to fire

char[512] g_req_body;
sz g_req_body_len;

// ---- client-side observation (worker thread fills these) ----

bool g_last_failed;
int g_last_fault_code;  // 0 = none, 1 = CONNECTION_ERROR, 2 = TIMEOUT, 3 = other
int g_last_status;
char[2048] g_last_body;
sz g_last_body_len;
char[2048] g_last_headers;
sz g_last_headers_len;

struct ServerPss
{
    char[2048] req_body;
    sz req_body_len;
}

fn int send_api_response(libwebsockets::Lws* wsi)
{
    char[512] buf;
    char* base = (char*)&buf[0];
    char* start = base + libwebsockets::LWS_PRE;
    char* end = base + buf.len;
    char* p = start;

    if (libwebsockets::lws_add_http_header_status(wsi, (uint)g_response_status, &p, end) != 0 ||
        libwebsockets::lws_add_http_header_by_token(wsi,
                libwebsockets::WSI_TOKEN_HTTP_CONTENT_TYPE, "text/plain", 10, &p, end) != 0 ||
        libwebsockets::lws_add_http_header_by_name(wsi, "server:", "lwsapi-test", 11, &p, end) != 0 ||
        libwebsockets::lws_add_http_header_content_length(wsi, (ulong)g_response_body_len, &p, end) != 0 ||
        libwebsockets::lws_finalize_http_header(wsi, &p, end) != 0)
    {
        return 1;
    }
    int hdr_len = (int)(p - start);
    if (libwebsockets::lws_write(wsi, start, hdr_len, libwebsockets::WRITE_HTTP_HEADERS) != hdr_len)
    {
        return 1;
    }

    if (g_response_body_len > 0)
    {
        char[512] body_buf;
        mem::copy((char*)&body_buf[0] + libwebsockets::LWS_PRE, &g_response_body[0],
                  g_response_body_len);
        if (libwebsockets::lws_write(wsi, (char*)&body_buf[0] + libwebsockets::LWS_PRE,
                                     g_response_body_len, libwebsockets::WRITE_HTTP) < 0)
        {
            return 1;
        }
    }
    return libwebsockets::lws_http_transaction_completed(wsi);
}

fn int test_server_callback(libwebsockets::Lws* wsi, libwebsockets::CallbackReason reason,
                            void* user, void* in_, sz len)
{
    ServerPss* pss = (ServerPss*)user;
    switch (reason)
    {
        case libwebsockets::CB_HTTP:
            if (g_silent) break;
            // requests with a body are answered once the body has arrived
            if (libwebsockets::lws_hdr_total_length(wsi, libwebsockets::WSI_TOKEN_HTTP_CONTENT_LENGTH) > 0) break;
            return send_api_response(wsi);
        case libwebsockets::CB_HTTP_BODY:
            if (pss.req_body_len + len <= (sz)pss.req_body.len)
            {
                mem::copy(&pss.req_body[pss.req_body_len], in_, len);
                pss.req_body_len += len;
            }
        case libwebsockets::CB_HTTP_BODY_COMPLETION:
            g_req_body_len = pss.req_body_len;
            mem::copy(&g_req_body[0], (char*)&pss.req_body[0], pss.req_body_len);
            return send_api_response(wsi);
        default:
            break;
    }
    return 0;
}

fn void configure_api_response(int status, String body, bool silent)
{
    g_response_status = status;
    g_response_body_len = body.len;
    mem::copy(&g_response_body[0], (char*)body.ptr, body.len);
    g_silent = silent;
    g_req_body_len = 0;
    g_last_failed = false;
    g_last_fault_code = 0;
    g_last_status = 0;
    g_last_body_len = 0;
    g_last_headers_len = 0;
}

struct ApiJob
{
    libwebsockets::Context* server_ctx;
    String url;
    String post_body;
    bool do_post;
    uint timeout_secs;
    bool failed;
    int fault_code;
    int resp_status;
    char[2048] resp_body;
    sz resp_body_len;
    char[2048] resp_headers;
    sz resp_headers_len;
}

// Runs one lws:: exchange on a worker thread while the main thread services
// the server context. Fully time-bounded: the client watchdog caps the whole
// exchange at `timeout_secs`, and the worker wakes the server loop.
fn void run_api_exchange(String vhost, String path, bool do_post, String post_body, uint timeout_secs)
{
    Server server = libwebsockets_test_common::start_server((char*)vhost.ptr,
            &test_server_callback, (sz)ServerPss::size, 4096);

    char[256] url_buf;
    String url = string::bformat(url_buf[..], "http://127.0.0.1:%d%s", server.port, path);

    ApiJob job = {};
    job.server_ctx = server.ctx;
    job.url = url;
    job.do_post = do_post;
    job.post_body = post_body;
    job.timeout_secs = timeout_secs;

    thread::Thread client;
    thread::Thread.create(&client, &api_job_thread, &job)!!;
    libwebsockets_test_common::run_until_client_done(&server, 1000000);
    thread::Thread.join(client)!!;
    libwebsockets_test_common::stop_server(&server);

    g_last_failed = job.failed;
    g_last_fault_code = job.fault_code;
    g_last_status = job.resp_status;
    g_last_body_len = job.resp_body_len;
    mem::copy(&g_last_body[0], (char*)&job.resp_body[0], job.resp_body_len);
    g_last_headers_len = job.resp_headers_len;
    mem::copy(&g_last_headers[0], (char*)&job.resp_headers[0], job.resp_headers_len);
}

fn int api_job_thread(void* arg)
{
    ApiJob* job = (ApiJob*)arg;
    lws::Client c = { .timeout_secs = job.timeout_secs };
    lws::Response? r = job.do_post ? c.post(job.url, job.post_body) : c.get(job.url);
    if (catch err = r)
    {
        job.failed = true;
        if (err == lws::CONNECTION_ERROR) { job.fault_code = 1; }
        else if (err == lws::TIMEOUT) { job.fault_code = 2; }
        else { job.fault_code = 3; }
    }
    else
    {
        job.resp_status = r.status;
        sz n = r.body.len < (sz)job.resp_body.len ? r.body.len : (sz)job.resp_body.len;
        mem::copy(&job.resp_body[0], (char*)r.body.ptr, n);
        job.resp_body_len = n;
        sz m = r.headers.len < (sz)job.resp_headers.len ? r.headers.len : (sz)job.resp_headers.len;
        mem::copy(&job.resp_headers[0], (char*)r.headers.ptr, m);
        job.resp_headers_len = m;
        r.free();
    }
    libwebsockets_test_common::client_done.store(true);
    libwebsockets::lws_cancel_service(job.server_ctx);
    return 0;
}

// ---- tests ----

fn void test_api_get_ok() @test
{
    configure_api_response(200, "hello from lws c3", false);
    run_api_exchange("lwsapi200", "/hello", false, "", 2);

    assert(!g_last_failed, "exchange failed");
    assert(g_last_status == 200, "expected 200");
    assert(g_last_body_len == "hello from lws c3".len, "body length mismatch");
    assert(g_last_body_len > 0 &&
           ((String)g_last_body[..g_last_body_len - 1]).starts_with("hello from lws c3"),
           "body content mismatch");

    String hb = {};
    if (g_last_headers_len > 0) hb = (String)g_last_headers[..g_last_headers_len - 1];
    assert(hb.contains("server: lwsapi-test"), "server header missing");
    assert(hb.contains("content-type: text/plain"), "content-type header missing");
    assert(!hb.contains("x-absent:"), "absent header must not appear");
}

fn void test_api_get_404() @test
{
    configure_api_response(404, "missing body", false);
    run_api_exchange("lwsapi404", "/missing", false, "", 2);

    assert(!g_last_failed, "exchange failed");
    assert(g_last_status == 404, "expected 404");
    assert(!(g_last_status >= 200 && g_last_status < 300), "404 must not be ok");
    assert(g_last_body_len == "missing body".len, "body length mismatch");
}

fn void test_api_post_body() @test
{
    configure_api_response(200, "post ack", false);
    run_api_exchange("lwsapipost", "/submit", true, "ping=42", 2);

    assert(!g_last_failed, "exchange failed");
    assert(g_last_status == 200, "expected 200");
    assert(g_last_body_len == "post ack".len, "body length mismatch");
    // the server must have seen the POST payload
    assert(g_req_body_len == "ping=42".len, "server body length mismatch");
    assert(g_req_body_len > 0 &&
           ((String)g_req_body[..g_req_body_len - 1]).starts_with("ping=42"),
           "server received wrong body");
}

fn void test_api_connection_error() @test
{
    // refused loopback connection; fails fast, no server needed
    lws::Client c = { .timeout_secs = 2 };
    lws::Response? r = c.get("http://127.0.0.1:1/nope");
    if (catch err = r)
    {
        assert(err == lws::CONNECTION_ERROR, "expected CONNECTION_ERROR");
        return;
    }
    unreachable("expected connection error");
}

fn void test_api_timeout() @test
{
    // server accepts but never answers: client watchdog must fire
    configure_api_response(200, "", true);
    run_api_exchange("lwsapitimeout", "/slow", false, "", 1);

    assert(g_last_failed, "expected timeout failure");
    assert(g_last_fault_code == 2, "expected TIMEOUT");
}
