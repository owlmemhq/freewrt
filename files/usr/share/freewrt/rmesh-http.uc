#!/usr/bin/ucode -S
// HTTPS call (GET/POST) with an Authorization: Bearer token, for providers:
// the core itself contacts no operator API; a provider that needs to call
// its own API with a token uses this helper so the token stays off argv.
// The caller supplies the URL; no domain or API shape is assumed here.
//
// Why not uclient-fetch: its --header must appear verbatim in argv (see
// openwrt/uclient uclient-fetch.c; --header is a required_argument with no
// file/environment path), so anyone can read the token from `ps` or
// /proc/<pid>/cmdline. This helper uses ucode's uclient + uloop modules and
// sets headers in-process via uclient.request(method, {headers:{...}})
// (uc_uclient_request reads headers from a ucode object, never from a child
// process argv). The token arrives only via the FREEWRT_RMESH_TOKEN
// environment variable, which does not show in `ps`/cmdline (only root can
// read /proc/<pid>/environ; same protection level as procd env secrets).
//
// Needs the ucode-mod-uclient and ucode-mod-uloop packages.
//
// verify:true needs a real trust anchor, otherwise ustream-ssl finds no CA
// and fails every request (not "no verification" but "verification with no
// material"). In the uclient ucode binding (uc_uclient_ssl_init), ca_files
// is an array of certificate file paths, each fed to
// ops->context_add_ca_crt_file; a glob pattern string does not work, so we
// expand it ourselves. Same directory/pattern uclient-fetch.c uses by
// default (/etc/ssl/certs/*.crt), populated by the ca-bundle package.
//
// File permissions rely on umask (the caller should umask 077 first; the
// child inherits it), not chmod-after-write: the file is created with the
// right mode, so there is no brief world-readable window to close.
//
// Any non-2xx status is a failure (status read via uc.status().status in
// the header_done callback); a body over 1 MiB is also a failure, so a
// huge response cannot exhaust memory.
//
// Usage: rmesh-http.uc <GET|POST> <url> <out-file> [<body-file>]
// Token: FREEWRT_RMESH_TOKEN environment variable (may be empty; empty
//        means no Authorization header is sent).
// Exit codes: 0 = complete 2xx response received (body written verbatim to
//             out-file; interpreting it is the caller's job);
//             1 = connection/timeout/non-2xx/oversize/other transport
//             failure; out-file is not created.
import { readfile, writefile } from 'fs';
let uloop = require('uloop');
let uclient = require('uclient');
let fs = require('fs');

const MAX_BODY = 1048576; // 1 MiB

let method = ARGV[0];
let url = ARGV[1];
let outfile = ARGV[2];
let bodyfile = ARGV[3];

if (!method || !url || !outfile) {
	warn("usage: rmesh-http.uc <GET|POST> <url> <out-file> [<body-file>]\n");
	exit(1);
}

let token = getenv('FREEWRT_RMESH_TOKEN');
let body = bodyfile ? readfile(bodyfile) : null;

let out = '';
let ok = false;
let http_status = null;

if (!uloop.init())
	exit(1);

// Declare first, assign after: writing let uc = uclient.new(..., {callbacks
// referencing uc}) hits ucode's temporal dead zone for let; a callback
// closure referencing uc before the statement finishes evaluating throws
// "Can't access lexical declaration 'uc' before initialization" (verified
// with real ucode).
let uc;
uc = uclient.new(url, null, {
	header_done: () => {
		http_status = uc.status().status;
	},
	data_read: () => {
		let d;
		while (length(d = uc.read()) > 0) {
			out += d;
			if (length(out) > MAX_BODY) {
				ok = false;
				uloop.end();
				return;
			}
		}
	},
	data_eof: () => {
		ok = true;
		uloop.end();
	},
	error: () => {
		ok = false;
		uloop.end();
	}
});

let cafiles = fs.glob('/etc/ssl/certs/*.crt') || [];
if (!uc || !uc.ssl_init({ verify: true, ca_files: cafiles }) || !uc.connect())
	exit(1);

let hdrs = { 'Content-Type': 'application/json' };
if (token)
	hdrs.Authorization = 'Bearer ' + token;

let req = { headers: hdrs };
if (body != null)
	req.post_data = body;

if (!uc.request(method, req))
	exit(1);

// 20s overall timeout; if data_eof has not fired by then the request is
// stuck and ok stays false. The timeout must use uloop.timer plus a
// no-argument run(): uloop.run(20000) returns immediately without running
// any callback, so every request would fail (measured on hardware).
uloop.timer(20000, () => uloop.end());
uloop.run();

if (!ok)
	exit(1);
if (http_status == null || http_status < 200 || http_status >= 300)
	exit(1);

writefile(outfile, out);
