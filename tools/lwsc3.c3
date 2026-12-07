module lwsc3_cli;

import lws;
import std::io;
import libc;

// lwsc3 — minimal HTTP/HTTPS CLI client built on module lws.
// Usage: lwsc3 <url>  (e.g. lwsc3 https://example.com/index.html)
// Prints the response body to stdout; exits 1 on request error or non-2xx HTTP status.

fn int main(String[] args)
{
    if (args.len < 2) {
        io::eprintn("usage: lwsc3 <url>");
        return 1;
    }
    String url = args[1];

    lws::Response? r = lws::get(url);
    if (catch err = r) {
        io::eprintfn("lwsc3: %s", err);
        return 1;
    }
    defer r.free();

    io::print(r.body);

    if (!r.ok()) {
        io::eprintfn("lwsc3: HTTP status %d", r.status);
        return 1;
    }

    return 0;
}
