module lwsc3_cli;

import lws;
import std::io;
import libc;

// lwsc3 — minimal HTTPS/HTTP client built on the lws:: API.
// Usage: lwsc3 <url>     e.g. lwsc3 https://example.com/index.html
// Prints the response body to stdout; exits non-zero on failure.

fn int main(int argc, char** argv)
{
    if (argc < 2) {
        io::eprintn("usage: lwsc3 <url>");
        return 1;
    }

    usz url_len = libc::strlen((ZString)argv[1]);
    String url = (String)argv[1][..url_len];

    lws::Response? r = lws::get(url);
    if (catch err = r) {
        io::eprintfn("lwsc3: %s", err);
        return 1;
    }

    bool ok = r.ok();
    io::print(r.body);
    r.free();
    libc::fflush(libc::stdout());
    if (!ok) {
        io::eprintfn("lwsc3: HTTP status %d", r.status);
        return 1;
    }
    return 0;
}