module grpc::h2_test @test;
import grpc::h2, std::collections::list, std::io;

fn void huffman_rfc7541_vectors_and_roundtrip()
{
	// RFC 7541 Appendix C.4.1 / C.4.2 / C.4.3 known wire vectors.
	char[*] vec_host = { 0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff };
	DString out;
	out.init(mem);
	defer out.free();

	h2::huffman_decode(vec_host[..], &out)!!;
	test::eq(out.str_view(), "www.example.com");

	out.clear();
	char[*] vec_nocache = { 0xa8, 0xeb, 0x10, 0x64, 0x9c, 0xbf };
	h2::huffman_decode(vec_nocache[..], &out)!!;
	test::eq(out.str_view(), "no-cache");

	// Round-trip gRPC paths & header values.
	String sample = "/game.v1.WorldService/Play?token=abc-123_XYZ&v=1";
	ByteWriter enc;
	enc.init(mem);
	defer (void)enc.destroy();
	h2::huffman_encode((char[])sample, &enc);

	out.clear();
	h2::huffman_decode(enc.array_view(), &out)!!;
	test::eq(out.str_view(), sample);

	// Invalid padding (0-bit in trailing pad) must be rejected.
	char[*] bad_pad = { 0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xfe };
	out.clear();
	test::@error(h2::huffman_decode(bad_pad[..], &out), h2::HUFFMAN_ERROR);
}

fn void hpack_static_literal_and_dynamic_decode()
{
	// Encode standard gRPC request headers using our stateless encoder.
	Header[*] req = {
		{ ":method", "POST" },
		{ ":scheme", "http" },
		{ ":path", "/game.v1.AuthService/Handshake" },
		{ ":authority", "127.0.0.1:50051" },
		{ "content-type", "application/grpc" },
		{ "te", "trailers" },
	};
	ByteWriter bw;
	bw.init(mem);
	defer (void)bw.destroy();
	h2::hpack_encode(req[..], &bw);

	HpackDecoder dec;
	dec.init(mem);
	defer dec.free();

	List {Header} decoded;
	decoded.init(mem);
	defer { h2::free_headers(&decoded, mem); decoded.free(); }

	dec.decode(bw.array_view(), &decoded, mem)!!;
	test::eq(decoded.len(), req.len);
	foreach (i, h : req)
	{
		test::eq(decoded[i].name, h.name);
		test::eq(decoded[i].value, h.value);
	}

	// RFC 7541 Appendix C.4.1 (Huffman + Incremental Indexing + Dynamic Table lookup).
	char[*] block1 = {
		0x82, 0x86, 0x84, 0x41, 0x8c,
		0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a, 0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff,
	};
	h2::free_headers(&decoded, mem);
	dec.decode(block1[..], &decoded, mem)!!;
	test::eq(decoded.len(), 4);
	test::eq(decoded[0].name, ":method");
	test::eq(decoded[0].value, "GET");
	test::eq(decoded[3].name, ":authority");
	test::eq(decoded[3].value, "www.example.com");

	// Second request references dynamic table index 62 (:authority = www.example.com).
	char[*] block2 = { 0x82, 0x86, 0x84, 0xbe };
	h2::free_headers(&decoded, mem);
	dec.decode(block2[..], &decoded, mem)!!;
	test::eq(decoded.len(), 4);
	test::eq(decoded[3].name, ":authority");
	test::eq(decoded[3].value, "www.example.com");

	// Dynamic table size update to 0 evicts entries; referencing index 62 now fails.
	char[*] block3 = { 0x20, 0xbe };
	h2::free_headers(&decoded, mem);
	test::@error(dec.decode(block3[..], &decoded, mem), h2::HPACK_INVALID_INDEX);
}

fn void frame_header_and_builders_roundtrip()
{
	ByteWriter bw;
	bw.init(mem);
	defer (void)bw.destroy();

	Setting[2] settings = {
		{ .id = HEADER_TABLE_SIZE, .value = 0 },
		{ .id = ENABLE_PUSH, .value = 0 },
	};
	h2::write_settings(&bw, settings[..]);
	FrameHeader h = h2::parse_frame_header(bw.array_view())!!;
	test::eq(h.length, 12u);
	test::eq(h.type, FrameType.SETTINGS);
	test::eq(h.flags, FrameFlags.NONE);
	test::eq((uint)h.stream_id, 0u);

	bw.index = 0;
	h2::write_window_update(&bw, 3, 65536);
	FrameHeader wu = h2::parse_frame_header(bw.array_view())!!;
	test::eq(wu.length, 4u);
	test::eq(wu.type, FrameType.WINDOW_UPDATE);
	test::eq((uint)wu.stream_id, 3u);

	// Header block split across HEADERS + CONTINUATION when > max_frame_size.
	bw.index = 0;
	char[] big = mem::new_array(char, h2::DEFAULT_MAX_FRAME_SIZE + 100);
	defer free(big);
	h2::write_headers_frame(&bw, 1, big, true, h2::DEFAULT_MAX_FRAME_SIZE);
	char[] wire = bw.array_view();
	FrameHeader first = h2::parse_frame_header(wire)!!;
	test::eq(first.type, FrameType.HEADERS);
	test::eq(first.length, h2::DEFAULT_MAX_FRAME_SIZE);
	test::eq(first.flags, FrameFlags.END_STREAM);

	sz second_off = h2::FRAME_HEADER_SIZE + (sz)first.length;
	FrameHeader cont = h2::parse_frame_header(wire[second_off..])!!;
	test::eq(cont.type, FrameType.CONTINUATION);
	test::eq(cont.length, 100u);
	test::eq(cont.flags, FrameFlags.END_HEADERS);
}
