module grpc::pb_test @test;
import grpc::pb;

fn void varint_roundtrip_and_boundaries()
{
	ulong[*] vals = {
		0, 1, 127, 128, 129, 300, 16383, 16384,
		uint::max, (ulong)int::max, ulong::max,
	};
	PbEncoder enc;
	enc.init(mem);
	defer enc.free();

	foreach (v : vals) enc.write_varint(v);

	PbDecoder dec = pb::decoder_init(enc.bytes());
	foreach (v : vals)
	{
		test::eq(dec.read_varint()!!, v);
	}
	test::eq(dec.eof(), true);
}

fn void zigzag_values()
{
	test::eq(pb::zigzag_encode32(0), 0u);
	test::eq(pb::zigzag_encode32(-1), 1u);
	test::eq(pb::zigzag_encode32(1), 2u);
	test::eq(pb::zigzag_encode32(-2), 3u);
	test::eq(pb::zigzag_encode32(int::max), 0xFFFFFFFEu);
	test::eq(pb::zigzag_encode32(int::min), 0xFFFFFFFFu);

	test::eq(pb::zigzag_decode32(pb::zigzag_encode32(0)), 0);
	test::eq(pb::zigzag_decode32(pb::zigzag_encode32(-1)), -1);
	test::eq(pb::zigzag_decode32(pb::zigzag_encode32(int::min)), int::min);
	test::eq(pb::zigzag_decode32(pb::zigzag_encode32(int::max)), int::max);

	test::eq(pb::zigzag_decode64(pb::zigzag_encode64(long::min)), long::min);
	test::eq(pb::zigzag_decode64(pb::zigzag_encode64(long::max)), long::max);
	test::eq(pb::zigzag_decode64(pb::zigzag_encode64(-1234567890123L)), -1234567890123L);
}

fn void scalar_and_packed_fields_roundtrip()
{
	PbEncoder enc;
	enc.init(mem);
	defer enc.free();

	enc.write_uint32(1, 42);
	enc.write_int32(2, -7);
	enc.write_sint32(3, -12345);
	enc.write_uint64(4, 0x1122334455667788uL);
	enc.write_bool(5, true);
	enc.write_float(6, 3.4f);
	enc.write_double(7, -0.625);
	enc.write_string(8, "Maren");
	enc.write_fixed32(9, 0xDEADBEEFu);
	enc.write_fixed64(10, 0xCAFEBABE12345678uL);
	float[3] tint = { 0.85f, 0.90f, 0.75f };
	enc.write_packed_float(11, tint[..]);
	ulong[3] despawns = { 100, 200, 300 };
	enc.write_packed_uint64(12, despawns[..]);
	// Default values should be omitted unless emit_default is set.
	sz before_defaults = enc.len();
	enc.write_uint32(13, 0);
	enc.write_bool(14, false);
	enc.write_string(15, "");
	enc.write_float(16, 0.0f);
	test::eq(enc.len(), before_defaults);
	enc.write_uint32(17, 0, emit_default: true);

	PbDecoder dec = pb::decoder_init(enc.bytes());
	test::eq(dec.next_tag()!!.field_number, 1u);
	test::eq(dec.read_uint32()!!, 42u);

	test::eq(dec.next_tag()!!.field_number, 2u);
	test::eq(dec.read_int32()!!, -7);

	test::eq(dec.next_tag()!!.field_number, 3u);
	test::eq(dec.read_sint32()!!, -12345);

	test::eq(dec.next_tag()!!.field_number, 4u);
	test::eq(dec.read_uint64()!!, 0x1122334455667788uL);

	test::eq(dec.next_tag()!!.field_number, 5u);
	test::eq(dec.read_bool()!!, true);

	test::eq(dec.next_tag()!!.field_number, 6u);
	test::eq_approx(dec.read_float()!!, 3.4f, places: 5);

	test::eq(dec.next_tag()!!.field_number, 7u);
	test::eq_approx(dec.read_double()!!, -0.625, places: 8);

	test::eq(dec.next_tag()!!.field_number, 8u);
	test::eq(dec.read_string()!!, "Maren");

	test::eq(dec.next_tag()!!.field_number, 9u);
	test::eq(dec.read_fixed32()!!, 0xDEADBEEFu);

	test::eq(dec.next_tag()!!.field_number, 10u);
	test::eq(dec.read_fixed64()!!, 0xCAFEBABE12345678uL);

	test::eq(dec.next_tag()!!.field_number, 11u);
	PbDecoder sub_f = dec.read_subdecoder()!!;
	test::eq_approx(sub_f.read_float()!!, 0.85f, places: 5);
	test::eq_approx(sub_f.read_float()!!, 0.90f, places: 5);
	test::eq_approx(sub_f.read_float()!!, 0.75f, places: 5);
	test::eq(sub_f.eof(), true);

	test::eq(dec.next_tag()!!.field_number, 12u);
	PbDecoder sub_u = dec.read_subdecoder()!!;
	test::eq(sub_u.read_uint64()!!, 100uL);
	test::eq(sub_u.read_uint64()!!, 200uL);
	test::eq(sub_u.read_uint64()!!, 300uL);
	test::eq(sub_u.eof(), true);

	test::eq(dec.next_tag()!!.field_number, 17u);
	test::eq(dec.read_uint32()!!, 0u);
	test::eq(dec.eof(), true);
}

fn void skip_unknown_fields_and_errors()
{
	PbEncoder enc;
	enc.init(mem);
	defer enc.free();

	enc.write_uint32(1, 99);
	enc.write_string(99, "ignored");
	enc.write_fixed32(100, 123);
	enc.write_fixed64(101, 456);
	enc.write_uint32(2, 77);

	PbDecoder dec = pb::decoder_init(enc.bytes());
	uint f1 = 0;
	uint f2 = 0;
	while (!dec.eof())
	{
		PbTag tag = dec.next_tag()!!;
		switch (tag.field_number)
		{
			case 1: f1 = dec.read_uint32()!!;
			case 2: f2 = dec.read_uint32()!!;
			default: dec.skip_field(tag.wire_type)!!;
		}
	}
	test::eq(f1, 99u);
	test::eq(f2, 77u);

	// Truncated varint.
	char[2] trunc = { 0x80, 0x80 };
	PbDecoder d_trunc = pb::decoder_init(trunc[..]);
	test::@error(d_trunc.read_varint(), pb::TRUNCATED);

	// Overlong varint (>10 bytes / 10th byte > 1).
	char[10] bad_v = { 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02 };
	PbDecoder d_bad = pb::decoder_init(bad_v[..]);
	test::@error(d_bad.read_varint(), pb::INVALID_VARINT);

	// Invalid tag (field 0).
	char[1] bad_tag = { 0x00 };
	PbDecoder d_tag = pb::decoder_init(bad_tag[..]);
	test::@error(d_tag.next_tag(), pb::INVALID_TAG);

	// Truncated length-delimited payload.
	char[3] trunc_len = { 0x0A, 0x05, 'a' };
	PbDecoder d_len = pb::decoder_init(trunc_len[..]);
	(void)d_len.next_tag()!!;
	test::@error(d_len.read_bytes(), pb::TRUNCATED);
}
