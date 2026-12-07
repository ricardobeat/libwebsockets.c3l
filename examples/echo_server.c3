module echo_server;

import libwebsockets;
import std::io;

const int ECHO_PORT = 9001;

// Every transmit buffer passed to lws_write must reserve LWS_PRE bytes before the payload.
const sz MAX_PAYLOAD = 2048;
const sz TX_BUF_SIZE = libwebsockets::LWS_PRE + MAX_PAYLOAD;

fn int echo_callback(libwebsockets::Lws* wsi, libwebsockets::CallbackReason reason, void* user, void* in_, sz len)
{
    switch (reason)
    {
        case libwebsockets::CB_ESTABLISHED:
            io::printn("echo: client connected");
        case libwebsockets::CB_RECEIVE: {
            if (len > MAX_PAYLOAD) {
                io::printn("echo: frame exceeds buffer size");
                return -1;
            }
            char[TX_BUF_SIZE] buf;
            mem::copy((char*)&buf[libwebsockets::LWS_PRE], in_, len);
            int n = libwebsockets::lws_write(wsi, (char*)&buf[libwebsockets::LWS_PRE], len, libwebsockets::WRITE_TEXT);
            if (n < 0) {
                io::printn("echo: write failed");
                return -1;
            }
            io::printn("echo: message echoed");
        }
        case libwebsockets::CB_CLOSED:
            io::printn("echo: client disconnected");
        default:
            break;
    }
    return 0;
}

libwebsockets::Protocols[2] protocols = {
    { .name = "echo", .callback = &echo_callback, .per_session_data_size = 0, .rx_buffer_size = 2048 },
    { .name = null, .callback = null },
};

fn int main()
{
    libwebsockets::lws_set_log_level(libwebsockets::LLL_ERR | libwebsockets::LLL_WARN | libwebsockets::LLL_NOTICE, null);

    libwebsockets::ContextCreationInfo info = {};
    libwebsockets::context_info_defaults(&info);
    info.port = ECHO_PORT;
    info.iface = "127.0.0.1";   // loopback only
    info.protocols = &protocols[0];
    info.vhost_name = "echo";
    info.options = libwebsockets::SERVER_OPTION_SKIP_SERVER_CANONICAL_NAME;

    libwebsockets::Context* ctx = libwebsockets::lws_create_context(&info);
    if (ctx == null) {
        io::eprintn("failed to create context");
        return 1;
    }

    io::printf("echo server listening on 127.0.0.1:%d (ws, protocol \"echo\")\n", ECHO_PORT);

    // Process up to 50 service events, then shut down. lws_service ignores
    // timeout_ms since lws 3.2 and blocks until an event arrives.
    for (int i = 0; i < 50; i++) {
        libwebsockets::lws_service(ctx, 100);
    }

    libwebsockets::lws_context_destroy(ctx);
    io::printn("echo server stopped");
    return 0;
}
