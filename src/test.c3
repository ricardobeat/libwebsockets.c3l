module libwebsockets;

import std::io;

fn void test_struct_sizes_match_c() @test
{
    ContextCreationInfo info = {};
    Protocols prot = {};
    ClientConnectInfo cli = {};
    assert(@sizeof(info) == 880, "ContextCreationInfo layout drifted from C");
    assert(@sizeof(prot) == 56, "Protocols layout drifted from C");
    assert(@sizeof(cli) == 264, "ClientConnectInfo layout drifted from C");
}

fn void test_lws_pre_constant() @test
{
    assert(LWS_PRE == 16, "LWS_PRE must be 16");
}

fn void test_callback_reason_values() @test
{
    assert(CB_ESTABLISHED == 0, "CB_ESTABLISHED must be 0");
    assert(CB_RECEIVE == 6, "CB_RECEIVE must be 6");
    assert(CB_SERVER_WRITEABLE == 11, "CB_SERVER_WRITEABLE must be 11");
    assert(CB_CLIENT_WRITEABLE == 10, "CB_CLIENT_WRITEABLE must be 10");
    assert(CB_CLOSED == 4, "CB_CLOSED must be 4");
    assert(CB_USER == 1000, "CB_USER must be 1000");
}

fn void test_write_protocol_values() @test
{
    assert(WRITE_TEXT == 0, "WRITE_TEXT must be 0");
    assert(WRITE_BINARY == 1, "WRITE_BINARY must be 1");
    assert(WRITE_PING == 5, "WRITE_PING must be 5");
    assert(WRITE_PONG == 6, "WRITE_PONG must be 6");
    assert(WRITE_NO_FIN == 0x80, "WRITE_NO_FIN must be 0x80");
}

fn void test_close_status_values() @test
{
    assert(CLOSE_STATUS_NORMAL == 1000, "CLOSE_STATUS_NORMAL must be 1000");
    assert(CLOSE_STATUS_ABNORMAL == 1006, "CLOSE_STATUS_ABNORMAL must be 1006");
    assert(CLOSE_STATUS_TLS_FAILURE == 1015, "CLOSE_STATUS_TLS_FAILURE must be 1015");
}

fn void test_server_option_flags() @test
{
    assert(SERVER_OPTION_DO_SSL_GLOBAL_INIT == 1 << 12, "SSL_GLOBAL_INIT flag must be bit 12");
    assert(SERVER_OPTION_VERIFY_HOSTNAME == 1ul << 32, "VERIFY_HOSTNAME must be bit 32");
    assert(SERVER_OPTION_REQUIRE_VALID_OPENSSL_CLIENT_CERT == (1 << 1) | (1 << 12),
        "REQUIRE_VALID_OPENSSL_CLIENT_CERT is a compound flag");
}

fn void test_lccscf_flags() @test
{
    assert(LCCSCF_USE_SSL == 1, "LCCSCF_USE_SSL must be 1");
    assert(LCCSCF_ALLOW_SELFSIGNED == 2, "LCCSCF_ALLOW_SELFSIGNED must be 2");
    assert(LCCSCF_NO_IPV6 == 0x10, "LCCSCF_NO_IPV6 must be 0x10");
}

fn void test_log_level_flags() @test
{
    assert(LLL_ERR == 1, "LLL_ERR must be bit 0");
    assert(LLL_WARN == 2, "LLL_WARN must be bit 1");
    assert(LLL_NOTICE == 4, "LLL_NOTICE must be bit 2");
}

fn void test_context_create_destroy() @test
{
    ContextCreationInfo info = {};
    context_info_defaults(&info);
    info.port = CONTEXT_PORT_NO_LISTEN;
    info.protocols = null;
    Context* ctx = lws_create_context(&info);
    assert(ctx != null, "context creation failed");
    lws_context_destroy(ctx);
}
