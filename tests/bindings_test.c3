module libwebsockets;

fn void test_struct_sizes_match_c() @test
{
    ContextCreationInfo info = {};
    Protocols prot = {};
    ClientConnectInfo cli = {};
    Extension ext = {};
    HttpMount mount = {};
    assert(@sizeof(info) == 1000, "ContextCreationInfo layout drifted from C");
    assert(@sizeof(prot) == 56, "Protocols layout drifted from C");
    assert(@sizeof(cli) == 288, "ClientConnectInfo layout drifted from C");
    assert(@sizeof(ext) == 24, "Extension layout drifted from C");
    assert(@sizeof(mount) == 128, "HttpMount layout drifted from C");
}

fn void test_lws_pre_constant() @test
{
    assert(LWS_PRE == 16, "LWS_PRE must be 16");
    assert(CONTEXT_PORT_NO_LISTEN == -1, "CONTEXT_PORT_NO_LISTEN must be -1");
    assert(CONTEXT_PORT_NO_LISTEN_SERVER == -2, "CONTEXT_PORT_NO_LISTEN_SERVER must be -2");
}

fn void test_callback_reason_values() @test
{
    assert((int)CallbackReason.ESTABLISHED == 0, "ESTABLISHED must be 0");
    assert((int)CallbackReason.RECEIVE == 6, "RECEIVE must be 6");
    assert((int)CallbackReason.SERVER_WRITEABLE == 11, "SERVER_WRITEABLE must be 11");
    assert((int)CallbackReason.CLIENT_WRITEABLE == 10, "CLIENT_WRITEABLE must be 10");
    assert((int)CallbackReason.CLOSED == 4, "CLOSED must be 4");
    assert((int)CallbackReason.USER == 1000, "USER must be 1000");
}

fn void test_write_protocol_values() @test
{
    assert((int)WriteProtocol.TEXT == 0, "TEXT must be 0");
    assert((int)WriteProtocol.BINARY == 1, "BINARY must be 1");
    assert((int)WriteProtocol.PING == 5, "PING must be 5");
    assert((int)WriteProtocol.PONG == 6, "PONG must be 6");
    assert((int)WriteProtocol.NO_FIN == 0x80, "NO_FIN must be 0x80");
}

fn void test_close_status_values() @test
{
    assert((int)CloseStatus.NORMAL == 1000, "NORMAL must be 1000");
    assert((int)CloseStatus.ABNORMAL == 1006, "ABNORMAL must be 1006");
    assert((int)CloseStatus.TLS_FAILURE == 1015, "TLS_FAILURE must be 1015");
}

fn void test_server_option_flags() @test
{
    assert((ulong)ServerOptions.DO_SSL_GLOBAL_INIT == 1ul << 12, "DO_SSL_GLOBAL_INIT must be bit 12");
    assert((ulong)ServerOptions.DISABLE_TLS_SESSION_CACHE == 1ul << 31, "DISABLE_TLS_SESSION_CACHE must be bit 31");
    assert((ulong)ServerOptions.VERIFY_HOSTNAME == 1ul << 32, "VERIFY_HOSTNAME must be bit 32");
    assert((ulong)ServerOptions.REQUIRE_VALID_OPENSSL_CLIENT_CERT == ((1ul << 1) | (1ul << 12)),
        "REQUIRE_VALID_OPENSSL_CLIENT_CERT is a compound flag");
}

fn void test_client_ssl_flags() @test
{
    ClientSslFlags use_ssl = { .use_ssl = true };
    ClientSslFlags selfsigned = { .allow_selfsigned = true };
    ClientSslFlags no_ipv6 = { .no_ipv6 = true };
    assert((int)use_ssl == 1, "use_ssl must be bit 0");
    assert((int)selfsigned == 2, "allow_selfsigned must be bit 1");
    assert((int)no_ipv6 == 0x10, "no_ipv6 must be bit 4");
}

fn void test_log_level_flags() @test
{
    LogLevel err = { .err = true };
    LogLevel warn = { .warn = true };
    LogLevel notice = { .notice = true };
    assert((int)err == 1, "err must be bit 0");
    assert((int)warn == 2, "warn must be bit 1");
    assert((int)notice == 4, "notice must be bit 2");
}

fn void test_context_create_destroy() @test
{
    ContextCreationInfo info = {};
    context_info_defaults(&info);
    info.port = CONTEXT_PORT_NO_LISTEN;
    info.protocols = null;
    Context* ctx = create_context(&info);
    assert(ctx != null, "context creation failed");
    context_destroy(ctx);
}
