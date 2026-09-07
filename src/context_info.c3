module libwebsockets;

fn void context_info_defaults(ContextCreationInfo* info) {
    _lws_context_info_defaults(info, null);
}
