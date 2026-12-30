module grpc::tls_test_support @feat(GRPC_TLS);
import grpc, grpc::loopback_test_support, std::thread;

// Test-only ECDSA P-256 CA + localhost/127.0.0.1 server certificate (valid 2026-2056).
const String TEST_CA_PEM =
	"-----BEGIN CERTIFICATE-----\n"
	"MIIBmjCCAUGgAwIBAgIUUX5EielEHtMPj2CX1Gi9obV5X0QwCgYIKoZIzj0EAwIw\n"
	"GjEYMBYGA1UEAwwPZ3JwYy1jMy10ZXN0LWNhMCAXDTI2MTIwNjE4MTQzMVoYDzIw\n"
	"NTYxMTI4MTgxNDMxWjAaMRgwFgYDVQQDDA9ncnBjLWMzLXRlc3QtY2EwWTATBgcq\n"
	"hkjOPQIBBggqhkjOPQMBBwNCAATNGiGg05JhTHuQS+V2dz7eUPMCLLgB2gcvLd9i\n"
	"lKOKwNCpvhysj64glmva6NpCcD58z5gFTOP3QGt4ozIQhThio2MwYTAdBgNVHQ4E\n"
	"FgQU68eWuz+ls2sNcl5vc19ZO/Q0qCUwHwYDVR0jBBgwFoAU68eWuz+ls2sNcl5v\n"
	"c19ZO/Q0qCUwDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYwCgYIKoZI\n"
	"zj0EAwIDRwAwRAIgJ1KmnVa2LMtW0tOGEsWVFg3rkSy7CQled311XjajFnQCIGcK\n"
	"0oeFY2hlmSMhqLKPGcG74QW9Y0kAOTmADFGlLdDF\n"
	"-----END CERTIFICATE-----\n";

const String TEST_SRV_CERT_PEM =
	"-----BEGIN CERTIFICATE-----\n"
	"MIIBwTCCAWigAwIBAgIUfzjesa1tGVckbWcaGiiLhjgF5sYwCgYIKoZIzj0EAwIw\n"
	"GjEYMBYGA1UEAwwPZ3JwYy1jMy10ZXN0LWNhMCAXDTI2MTIwNjE4MTQzMVoYDzIw\n"
	"NTYxMTI4MTgxNDMxWjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwWTATBgcqhkjOPQIB\n"
	"BggqhkjOPQMBBwNCAAQtxYsbgrRLmZCF6saiVmNCffEc5t7rl4BgZ4S3Y/kcMkpv\n"
	"jg/rzFVBn1chAV2QKnkPrIl0HK26YE/SZbqe0L6Ao4GPMIGMMAkGA1UdEwQCMAAw\n"
	"DgYDVR0PAQH/BAQDAgeAMBMGA1UdJQQMMAoGCCsGAQUFBwMBMBoGA1UdEQQTMBGC\n"
	"CWxvY2FsaG9zdIcEfwAAATAdBgNVHQ4EFgQUlJieLLYwFxDgMmxUG01lvJfETS0w\n"
	"HwYDVR0jBBgwFoAU68eWuz+ls2sNcl5vc19ZO/Q0qCUwCgYIKoZIzj0EAwIDRwAw\n"
	"RAIgZd35hGQ+1qo/BmamhiR21ssxii9Z1JAdOV9fHNm1kl0CIBIBw4gQe8uvs2UC\n"
	"NoSAI6QNGd8FJ4iyhANTNPA+0j23\n"
	"-----END CERTIFICATE-----\n";

const String TEST_SRV_KEY_PEM =
	"-----BEGIN EC PRIVATE KEY-----\n"
	"MHcCAQEEIB0a3LpdUa7jW2OQTlhh3d7Pahb0nRmI4QOLX5jcPlB+oAoGCCqGSM49\n"
	"AwEHoUQDQgAELcWLG4K0S5mQherGolZjQn3xHObe65eAYGeEt2P5HDJKb44P68xV\n"
	"QZ9XIQFdkCp5D6yJdBytumBP0mW6ntC+gA==\n"
	"-----END EC PRIVATE KEY-----\n";

// Unrelated CA used to verify untrusted server certificates are rejected.
const String TEST_OTHER_CA_PEM =
	"-----BEGIN CERTIFICATE-----\n"
	"MIIBnTCCAUOgAwIBAgIUMVHZcZIEz1O7ZuH6fFmrj3fiz80wCgYIKoZIzj0EAwIw\n"
	"GzEZMBcGA1UEAwwQZ3JwYy1jMy1vdGhlci1jYTAgFw0yNjEyMDYxODE0MzFaGA8y\n"
	"MDU2MTEyODE4MTQzMVowGzEZMBcGA1UEAwwQZ3JwYy1jMy1vdGhlci1jYTBZMBMG\n"
	"ByqGSM49AgEGCCqGSM49AwEHA0IABOBDQSZthvd9ul7vCG9RJYMsPHZnsPTLZM6d\n"
	"hclJeqyjQTFeWmJjKT8Lz1SRERprv68VaNLb34UTeuQHTQaC02ajYzBhMB0GA1Ud\n"
	"DgQWBBQBuWZTsiqEkrYj/2OPNwk4+dJkWzAfBgNVHSMEGDAWgBQBuWZTsiqEkrYj\n"
	"/2OPNwk4+dJkWzAPBgNVHRMBAf8EBTADAQH/MA4GA1UdDwEB/wQEAwIBBjAKBggq\n"
	"hkjOPQQDAgNIADBFAiADuwQ9WGerfJ6F7mIUSdoKu7kfcAU3H5hAwVbKNF6VSwIh\n"
	"AK829YebGh5zpwQDu+vN14otPH74gNR+KHDV4uRr7msb\n"
	"-----END CERTIFICATE-----\n";

struct TlsServerThreadArgs
{
	Allocator allocator;
	GrpcServer* server;
	bool stop;
}

fn int run_tls_server_loop(void* arg)
{
	TlsServerThreadArgs* a = (TlsServerThreadArgs*)arg;
	mem::@scoped(a.allocator)
	{
		@pool_init(mem, 64 * 1024)
		{
			while (!@atomic_load(a.stop))
			{
				a.server.poll_once(5);
			}
		};
	};
	return 0;
}

module grpc::tls_test @test @feat(GRPC_TLS);
import grpc, grpc::h2, grpc::pb, grpc::transport, grpc::loopback_test_support, grpc::tls_test_support, std::thread;

fn void tls_loopback_unary_and_bidi_verified()
{
	GrpcServer srv;
	srv.init_tls(mem, "127.0.0.1", 0, {
		.cert_pem = tls_test_support::TEST_SRV_CERT_PEM,
		.key_pem = tls_test_support::TEST_SRV_KEY_PEM,
	})!!;
	defer srv.free();

	TestHandshakeHandler hs_handler = { .expected_hash = "338f1337fd753386" };
	TestErrorHandler err_handler;
	TestPlayHandler play_handler;

	srv.register_unary("/game.v1.AuthService/Handshake", &hs_handler);
	srv.register_unary("/game.v1.AuthService/Forbidden", &err_handler);
	srv.register_bidi("/game.v1.WorldService/Play", &play_handler);

	ushort port = srv.local_port()!!;
	TlsServerThreadArgs args = { .allocator = mem, .server = &srv, .stop = false };
	Thread server_thread;
	server_thread.create(&tls_test_support::run_tls_server_loop, &args)!!;
	defer
	{
		@atomic_store(args.stop, true);
		(void)server_thread.join();
	}

	GrpcClient client;
	client.connect_tls(mem, "127.0.0.1", (int)port, {
		.ca_pem = tls_test_support::TEST_CA_PEM,
	}, 5000)!!;
	defer client.free();

	test::eq(client.tls_version(), "TLSv1.3");
	test::eq(client.tls_alpn(), "h2");

	// 1. Unary OK over TLS 1.3 + ALPN h2.
	PbEncoder req;
	req.init(mem);
	defer req.free();
	req.write_uint32(1, 1);
	req.write_string(2, "338f1337fd753386");

	UnaryResponse resp = client.unary("/game.v1.AuthService/Handshake", req.bytes(), mem, 5000)!!;
	defer resp.free(mem);
	test::eq(resp.status, StatusCode.OK);
	test::gt(resp.payload.len, (sz)0);

	// 2. Unary error status over TLS.
	UnaryResponse err_resp = client.unary("/game.v1.AuthService/Forbidden", {}, mem, 5000)!!;
	defer err_resp.free(mem);
	test::eq(err_resp.status, StatusCode.PERMISSION_DENIED);
	test::eq(err_resp.message, "banned 100%: invalid token\n");

	// 3. Bidi stream including a 24 KiB payload spanning multiple TLS records + H2 DATA frames.
	StreamId sid = client.open_bidi("/game.v1.WorldService/Play")!!;

	char[] big = alloc::new_array(mem, char, 24 * 1024);
	defer alloc::free(mem, big.ptr);
	foreach (i, &b : big) *b = (char)((i * 31 + 7) & 0xFF);

	client.send_message(sid, "hello-tls")!!;
	client.send_message(sid, big)!!;
	client.half_close(sid)!!;

	int got = 0;
	bool eof = false;
	for (int iter = 0; iter < 500 && !eof; iter++)
	{
		client.step(10)!!;
		while (true)
		{
			char[]? msg = client.recv_message(sid, mem);
			if (catch err = msg)
			{
				if (err == grpc::NO_MESSAGE) break;
				if (err == grpc::STREAM_EOF)
				{
					eof = true;
					break;
				}
				assert(false, "unexpected TLS bidi recv error");
			}
			defer if (msg.len > 0) alloc::free(mem, msg.ptr);
			got++;
			PbDecoder dec = pb::decoder_init(msg);
			ulong seq = 0;
			char[] echoed = {};
			while (!dec.eof())
			{
				PbTag tag = dec.next_tag()!!;
				switch (tag.field_number)
				{
					case 1: seq = dec.read_uint64()!!;
					case 2: echoed = dec.read_bytes()!!;
					default: dec.skip_field(tag.wire_type)!!;
				}
			}
			test::eq(seq, (ulong)got);
			if (got == 1) test::eq((String)echoed, "hello-tls");
			if (got == 2)
			{
				test::eq(echoed.len, big.len);
				test::eq(echoed[0], big[0]);
				test::eq(echoed[^1], big[^1]);
			}
		}
	}
	test::eq(got, 2);
	test::eq(eof, true);
	GrpcStatus st = client.stream_status(sid)!!;
	test::eq(st.code, StatusCode.OK);
	test::eq(st.message, "bye");
	client.close_stream(sid);
}

fn void tls_rejects_untrusted_and_wrong_hostname()
{
	GrpcServer srv;
	srv.init_tls(mem, "127.0.0.1", 0, {
		.cert_pem = tls_test_support::TEST_SRV_CERT_PEM,
		.key_pem = tls_test_support::TEST_SRV_KEY_PEM,
	})!!;
	defer srv.free();

	TestHandshakeHandler hs_handler = { .expected_hash = "ok" };
	srv.register_unary("/game.v1.AuthService/Handshake", &hs_handler);

	ushort port = srv.local_port()!!;
	TlsServerThreadArgs args = { .allocator = mem, .server = &srv, .stop = false };
	Thread server_thread;
	server_thread.create(&tls_test_support::run_tls_server_loop, &args)!!;
	defer
	{
		@atomic_store(args.stop, true);
		(void)server_thread.join();
	}

	// 1. Untrusted CA must fail certificate verification.
	GrpcClient bad_ca;
	test::@error(bad_ca.connect_tls(mem, "127.0.0.1", (int)port, {
		.ca_pem = tls_test_support::TEST_OTHER_CA_PEM,
	}, 3000), transport::TLS_VERIFY_FAILED);
	test::gt(bad_ca.last_error().len, (sz)0);

	// 2. Trusted CA but wrong hostname must fail certificate verification.
	GrpcClient bad_host;
	test::@error(bad_host.connect_tls(mem, "127.0.0.1", (int)port, {
		.ca_pem = tls_test_support::TEST_CA_PEM,
		.server_name = "wrong.example.test",
	}, 3000), transport::TLS_VERIFY_FAILED);
	test::gt(bad_host.last_error().len, (sz)0);

	// 3. Matching DNS SAN override ("localhost") succeeds.
	GrpcClient dns_ok;
	dns_ok.connect_tls(mem, "127.0.0.1", (int)port, {
		.ca_pem = tls_test_support::TEST_CA_PEM,
		.server_name = "localhost",
	}, 3000)!!;
	defer dns_ok.free();
	test::eq(dns_ok.tls_alpn(), "h2");

	// 4. Explicit insecure_skip_verify opts out of CA verification.
	GrpcClient insecure_ok;
	insecure_ok.connect_tls(mem, "127.0.0.1", (int)port, {
		.insecure_skip_verify = true,
	}, 3000)!!;
	defer insecure_ok.free();
	test::eq(insecure_ok.tls_version(), "TLSv1.3");

	// 5. Direct TlsTransport peer fingerprint matches PEM leaf certificate fingerprint.
	char[32] expected_fp = transport::cert_pem_sha256(tls_test_support::TEST_SRV_CERT_PEM)!!;
	transport::TcpTransport tcp_fp = transport::tcp_connect("127.0.0.1", (int)port, 3000)!!;
	defer tcp_fp.close();
	transport::TlsConfig cfg_fp;
	cfg_fp.init_client({ .insecure_skip_verify = true })!!;
	defer cfg_fp.free();
	transport::TlsTransport tls_fp;
	tls_fp.init(&cfg_fp, &tcp_fp, "127.0.0.1")!!;
	defer tls_fp.free();
	tls_fp.handshake(3000)!!;
	char[32] actual_fp = tls_fp.peer_cert_sha256()!!;
	test::eq((String)actual_fp[..], (String)expected_fp[..]);
}

fn void tls_rejects_bad_config_and_plaintext_peer()
{
	TlsConfig bad_cfg;
	test::@error(bad_cfg.init_client({ .ca_pem = "not-a-valid-pem" }), transport::TLS_CONFIG_FAILED);
	test::gt(bad_cfg.last_error().len, (sz)0);

	TlsConfig no_roots;
	test::@error(no_roots.init_client({ .no_system_roots = true }), transport::TLS_CONFIG_FAILED);

	// Connecting via TLS to a cleartext h2c server must fail cleanly without hurting the server.
	GrpcServer plain_srv;
	plain_srv.init(mem, "127.0.0.1", 0)!!;
	defer plain_srv.free();
	TestHandshakeHandler hs_handler = { .expected_hash = "abc" };
	plain_srv.register_unary("/game.v1.AuthService/Handshake", &hs_handler);

	ushort port = plain_srv.local_port()!!;
	TlsServerThreadArgs args = { .allocator = mem, .server = &plain_srv, .stop = false };
	Thread server_thread;
	server_thread.create(&tls_test_support::run_tls_server_loop, &args)!!;
	defer
	{
		@atomic_store(args.stop, true);
		(void)server_thread.join();
	}

	GrpcClient tls_cli;
	if (catch err = tls_cli.connect_tls(mem, "127.0.0.1", (int)port, { .insecure_skip_verify = true }, 2000))
	{
		assert(err == transport::TLS_HANDSHAKE_FAILED || err == transport::EOF, "expected TLS handshake failure against h2c server");
	}
	else
	{
		tls_cli.free();
		assert(false, "TLS connect should not succeed against cleartext h2c server");
	}

	// Plaintext h2c client still works fine on the same server.
	GrpcClient plain_cli;
	plain_cli.connect_tcp(mem, "127.0.0.1", (int)port, 2000)!!;
	defer plain_cli.free();
	PbEncoder req;
	req.init(mem);
	defer req.free();
	req.write_uint32(1, 1);
	req.write_string(2, "abc");
	UnaryResponse resp = plain_cli.unary("/game.v1.AuthService/Handshake", req.bytes(), mem, 2000)!!;
	defer resp.free(mem);
	test::eq(resp.status, StatusCode.OK);
}

module grpc::tls_disabled_test @test @feat(!GRPC_TLS);
import grpc, grpc::transport;

fn void tls_returns_unsupported_without_feature()
{
	test::eq(transport::TLS_ENABLED, false);
	GrpcClient client;
	test::@error(client.connect_tls(mem, "127.0.0.1", 443), transport::TLS_UNSUPPORTED);
	test::gt(client.last_error().len, (sz)0);

	GrpcServer srv;
	test::@error(srv.init_tls(mem, "127.0.0.1", 0, { .cert_pem = "x", .key_pem = "y" }), transport::TLS_UNSUPPORTED);
}
