module libwebsockets_test_lwsapi;

import lws;
import libwebsockets;
import libwebsockets_test_common;
import std::core::mem;
import std::core::string;
import std::thread;

// Integration tests for the lws:: client API against a loopback libwebsockets
// server. Every exchange is time-bounded: the client applies a short watchdog
// timeout, the server event loop is capped, and refused-connection tests are
// immediate.

// ---- server-side configuration and request capture (main thread) ----

const sz TEST_BODY_CAP = 8192;

int g_response_status = 200;
char[TEST_BODY_CAP] g_response_body;
sz g_response_body_len;
bool g_silent;          // never answer: forces the client watchdog to fire

char[TEST_BODY_CAP] g_req_body;
sz g_req_body_len;

// ---- client-side observation (worker thread fills these) ----

bool g_last_failed;
int g_last_fault_code;  // 0 = none, 1 = CONNECTION_ERROR, 2 = TIMEOUT, 3 = other
int g_last_status;
bool g_last_ok;
char[TEST_BODY_CAP] g_last_body;
sz g_last_body_len;
char[2048] g_last_headers;
sz g_last_headers_len;
char[128] g_last_ct_hdr;
sz g_last_ct_hdr_len;
char[128] g_last_srv_hdr;
sz g_last_srv_hdr_len;
sz g_last_absent_hdr_len;

struct ServerPss
{
    char[TEST_BODY_CAP] req_body;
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
        char[libwebsockets::LWS_PRE + TEST_BODY_CAP] body_buf;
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
    g_last_ok = false;
    g_last_body_len = 0;
    g_last_headers_len = 0;
    g_last_ct_hdr_len = 0;
    g_last_srv_hdr_len = 0;
    g_last_absent_hdr_len = 0;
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
    bool resp_ok;
    char[TEST_BODY_CAP] resp_body;
    sz resp_body_len;
    char[2048] resp_headers;
    sz resp_headers_len;
    char[128] ct_hdr;
    sz ct_hdr_len;
    char[128] srv_hdr;
    sz srv_hdr_len;
    sz absent_hdr_len;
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

    libwebsockets_test_common::client_done.store(false);
    thread::Thread client;
    thread::Thread.create(&client, &api_job_thread, &job)!!;
    libwebsockets_test_common::run_until_client_done(&server, 1000000);
    thread::Thread.join(client)!!;
    libwebsockets_test_common::stop_server(&server);

    g_last_failed = job.failed;
    g_last_fault_code = job.fault_code;
    g_last_status = job.resp_status;
    g_last_ok = job.resp_ok;
    g_last_body_len = job.resp_body_len;
    mem::copy(&g_last_body[0], (char*)&job.resp_body[0], job.resp_body_len);
    g_last_headers_len = job.resp_headers_len;
    mem::copy(&g_last_headers[0], (char*)&job.resp_headers[0], job.resp_headers_len);
    g_last_ct_hdr_len = job.ct_hdr_len;
    mem::copy(&g_last_ct_hdr[0], (char*)&job.ct_hdr[0], job.ct_hdr_len);
    g_last_srv_hdr_len = job.srv_hdr_len;
    mem::copy(&g_last_srv_hdr[0], (char*)&job.srv_hdr[0], job.srv_hdr_len);
    g_last_absent_hdr_len = job.absent_hdr_len;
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
        job.resp_ok = r.ok();
        sz n = r.body.len < (sz)job.resp_body.len ? r.body.len : (sz)job.resp_body.len;
        mem::copy(&job.resp_body[0], (char*)r.body.ptr, n);
        job.resp_body_len = n;
        sz m = r.headers.len < (sz)job.resp_headers.len ? r.headers.len : (sz)job.resp_headers.len;
        mem::copy(&job.resp_headers[0], (char*)r.headers.ptr, m);
        job.resp_headers_len = m;

        String ct = r.header("Content-Type");
        sz cl = ct.len < (sz)job.ct_hdr.len ? ct.len : (sz)job.ct_hdr.len;
        mem::copy(&job.ct_hdr[0], (char*)ct.ptr, cl);
        job.ct_hdr_len = cl;

        String srv = r.header("SERVER");
        sz sl = srv.len < (sz)job.srv_hdr.len ? srv.len : (sz)job.srv_hdr.len;
        mem::copy(&job.srv_hdr[0], (char*)srv.ptr, sl);
        job.srv_hdr_len = sl;

        job.absent_hdr_len = r.header("X-Absent").len;

        r.free();
        r.free(); // verify idempotent free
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
    assert(g_last_ok, "200 must be ok");
    assert(g_last_body_len == "hello from lws c3".len, "body length mismatch");
    assert(g_last_body_len > 0 &&
           ((String)g_last_body[..g_last_body_len - 1]).starts_with("hello from lws c3"),
           "body content mismatch");

    assert(g_last_ct_hdr_len == "text/plain".len &&
           ((String)g_last_ct_hdr[..g_last_ct_hdr_len - 1]) == "text/plain",
           "Response.header(Content-Type) mismatch");
    assert(g_last_srv_hdr_len == "lwsapi-test".len &&
           ((String)g_last_srv_hdr[..g_last_srv_hdr_len - 1]) == "lwsapi-test",
           "Response.header(SERVER) mismatch");
    assert(g_last_absent_hdr_len == 0, "Response.header(X-Absent) must be empty");
}

fn void test_api_get_404() @test
{
    configure_api_response(404, "missing body", false);
    run_api_exchange("lwsapi404", "/missing", false, "", 2);

    assert(!g_last_failed, "exchange failed");
    assert(g_last_status == 404, "expected 404");
    assert(!g_last_ok, "404 must not be ok");
    assert(g_last_body_len == "missing body".len, "body length mismatch");
}

fn void test_api_post_body() @test
{
    configure_api_response(200, "post ack", false);
    run_api_exchange("lwsapipost", "/submit", true, "ping=42", 2);

    assert(!g_last_failed, "exchange failed");
    assert(g_last_status == 200, "expected 200");
    assert(g_last_body_len == "post ack".len, "body length mismatch");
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

fn void test_api_large_bodies() @test
{
    char[6000] req_payload;
    char[6000] resp_payload;
    for (usz i = 0; i < 6000; i++)
    {
        req_payload[i] = (char)('a' + (i % 26));
        resp_payload[i] = (char)('A' + (i % 26));
    }

    configure_api_response(200, (String)resp_payload[..], false);
    run_api_exchange("lwsapilarge", "/large", true, (String)req_payload[..], 3);

    assert(!g_last_failed, "large exchange failed");
    assert(g_last_status == 200, "expected 200");
    assert(g_last_body_len == 6000, "large response body length mismatch");
    assert(g_last_body[0] == 'A' && g_last_body[5999] == resp_payload[5999],
           "large response body content mismatch");
    assert(g_req_body_len == 6000, "large POST body length mismatch");
    assert(g_req_body[0] == 'a' && g_req_body[5999] == req_payload[5999],
           "large POST body content mismatch");
}

fn void test_api_url_errors() @test
{
    String[*] bad_urls = {
        "",
        "://example.com",
        "http://",
        "http:///path",
        "http://example.com:",
        "http://:80/foo",
        "ftp://example.com/",
        "http://example.com:0/",
        "http://example.com:65536/",
        "http://example.com:99999999999999999999/",
        "http://example.com:abc/",
    };

    foreach (u : bad_urls)
    {
        lws::Response? r = lws::get(u);
        if (catch err = r)
        {
            assert(err == lws::URL_ERROR, "expected URL_ERROR");
            continue;
        }
        r.free();
        unreachable("expected URL_ERROR for malformed URL");
    }
}

fn void test_api_response_zero_free() @test
{
    lws::Response r = {};
    assert(!r.ok(), "zero Response must not be ok");
    assert(r.header("content-type").len == 0, "zero Response must have no headers");
    r.free();
    r.free();
}
