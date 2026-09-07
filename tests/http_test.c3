module libwebsockets_test_http;

import libwebsockets;
import libwebsockets_test_common;
import std::io;
import std::core::mem;
import std::thread;

// ---- server-side observation state, filled in by the callback ----

int g_host_len;
char[64] g_uri;
int g_uri_len;

// ---- per-test response configuration ----

int g_response_status = 200;
char[256] g_response_body;
sz g_response_body_len;
bool g_add_custom_header;

// ---- client-side observation state ----

int g_last_status;
char[512] g_last_body;
sz g_last_body_len;
bool g_last_has_custom_header;
bool g_last_failed;

// Generic HTTP callback: responds with the configured status/body and
// records what lws reported about the request (header API exercise).
fn int http_callback(libwebsockets::Lws* wsi, libwebsockets::CallbackReason reason,
                     void* user, void* in_, sz len)
{
    switch (reason)
    {
        case libwebsockets::CB_HTTP: {
            g_host_len = libwebsockets::lws_hdr_total_length(wsi, libwebsockets::WSI_TOKEN_HOST);
            g_uri_len = libwebsockets::lws_hdr_copy(wsi, &g_uri[0], g_uri.len,
                                                    libwebsockets::WSI_TOKEN_GET_URI);

            char[512] buf;
            char* base = (char*)&buf[0];
            char* start = base + libwebsockets::LWS_PRE;
            char* end = base + buf.len;
            char* p = start;

            if (libwebsockets::lws_add_http_header_status(wsi, (uint)g_response_status, &p, end) != 0 ||
                libwebsockets::lws_add_http_header_by_token(wsi,
                        libwebsockets::WSI_TOKEN_HTTP_CONTENT_TYPE, "text/plain",
                        10, &p, end) != 0)
            {
                return 1;
            }
            if (g_add_custom_header &&
                libwebsockets::lws_add_http_header_by_name(wsi, "x-lws-c3:",
                        "c3test", 6, &p, end) != 0)
            {
                return 1;
            }
            if (libwebsockets::lws_add_http_header_content_length(wsi,
                        (ulong)g_response_body_len, &p, end) != 0 ||
                libwebsockets::lws_finalize_http_header(wsi, &p, end) != 0)
            {
                return 1;
            }
            int hdr_len = (int)(p - start);
            if (libwebsockets::lws_write(wsi, start, hdr_len,
                                         libwebsockets::WRITE_HTTP_HEADERS) != hdr_len)
            {
                return 1;
            }

            // body needs LWS_PRE headroom of its own
            char[512] body_buf;
            mem::copy((char*)&body_buf[0] + libwebsockets::LWS_PRE, &g_response_body[0],
                      g_response_body_len);
            if (g_response_body_len > 0 &&
                libwebsockets::lws_write(wsi, (char*)&body_buf[0] + libwebsockets::LWS_PRE,
                                         g_response_body_len, libwebsockets::WRITE_HTTP) < 0)
            {
                return 1;
            }
            return libwebsockets::lws_http_transaction_completed(wsi);
        }
        default:
            break;
    }
    return 0;
}

fn void configure_http_response(int status, String body, bool custom_header)
{
    g_response_status = status;
    g_response_body_len = body.len;
    mem::copy(&g_response_body[0], (char*)body.ptr, body.len);
    g_add_custom_header = custom_header;
    g_host_len = 0;
    g_uri_len = 0;
    g_last_status = 0;
    g_last_body_len = 0;
    g_last_has_custom_header = false;
    g_last_failed = false;
}

// Start the server, run one GET exchange on a worker thread while the main
// thread services the event loop, then tear down. The worker is fully
// time-bounded and wakes the service loop with lws_cancel_service, so this
// can never hang the suite (see CLIENT_TIMEOUT_MS).
fn void run_http_test(String vhost_name, String path)
{
    Server server = libwebsockets_test_common::start_server((char*)vhost_name.ptr, &http_callback, 0, 4096);

    libwebsockets_test_common::HttpClientJob job = {};
    job.ctx = server.ctx;
    job.port = server.port;
    job.fill_get(server.port, path);

    thread::Thread client;
    thread::Thread.create(&client, &libwebsockets_test_common::http_job_thread, &job)!!;
    libwebsockets_test_common::run_until_client_done(&server, 100000);
    thread::Thread.join(client)!!;
    libwebsockets_test_common::stop_server(&server);

    libwebsockets_test_common::HttpResult result = job.result();
    g_last_failed = result.failed;
    g_last_status = result.status;
    sz n = result.body.len < g_last_body.len ? result.body.len : g_last_body.len;
    mem::copy(&g_last_body[0], (char*)result.body.ptr, n);
    g_last_body_len = result.body.len;
    g_last_has_custom_header = result.headers.contains("x-lws-c3: c3test");
}

// ---- tests ----

fn void test_http_get_200() @test
{
    configure_http_response(200, "hello from lws-c3", false);
    run_http_test("http200", "/hello");

    assert(!g_last_failed, "client exchange failed");
    assert(g_last_status == 200, "expected 200 response");
    assert(g_last_body_len == "hello from lws-c3".len, "body length mismatch");
    assert(((String)g_last_body[..g_last_body_len - 1]).starts_with("hello from lws-c3"),
        "body content mismatch");
    assert(!g_last_has_custom_header, "custom header must be absent when disabled");
    assert(g_host_len >= "127.0.0.1".len, "server should see the Host header");
    assert(g_uri_len == "/hello".len, "lws_hdr_copy should return path length");
    assert(((String)g_uri[..g_uri_len - 1]).starts_with("/hello"), "path mismatch");
}

fn void test_http_get_404() @test
{
    configure_http_response(404, "not found", false);
    run_http_test("http404", "/missing");

    assert(!g_last_failed, "client exchange failed");
    assert(g_last_status == 404, "expected 404 response");
    assert(g_last_body_len == "not found".len, "body length mismatch");
    assert(g_uri_len == "/missing".len, "path should be reported");
}

fn void test_http_custom_header() @test
{
    configure_http_response(200, "custom header test", true);
    run_http_test("httphdr", "/custom");

    assert(!g_last_failed, "client exchange failed");
    assert(g_last_status == 200, "expected 200 response");
    assert(g_last_has_custom_header, "x-lws-c3 header should reach the client");
}

fn void test_http_hdr_copy_matches_request() @test
{
    configure_http_response(200, "hdr check", false);
    run_http_test("httpuricheck", "/header-check");

    assert(!g_last_failed, "client exchange failed");
    assert(g_uri_len == "/header-check".len, "lws_hdr_copy length mismatch");
    assert(((String)g_uri[..g_uri_len - 1]).starts_with("/header-check"),
        "lws_hdr_copy should return the request path");
}
