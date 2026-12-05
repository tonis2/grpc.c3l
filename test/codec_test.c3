module grpc::codec_test_types;
import grpc::pb;

constset Color : inline int
{
	COLOR_NONE = 0,
	COLOR_RED = 1,
	COLOR_BLUE = 2,
}

struct Item
{
	String label @PbField(1);
	int count @PbField(2);
}

struct Vec2
{
	float x @PbField(1);
	float y @PbField(2);
}

struct Sprite
{
	Vec2 pos @PbField(1);
	uint id @PbField(2);
}

enum PayloadCase : char
{
	NONE,
	NOTE,
	CODE,
	ITEM,
}

struct KitchenSink
{
	double d @PbField(1);
	float f @PbField(2);
	int i32 @PbField(3);
	long i64 @PbField(4);
	uint u32 @PbField(5);
	ulong u64 @PbField(6);
	int s32 @PbSint(7);
	long s64 @PbSint(8);
	uint f32 @PbFixed(9);
	ulong f64 @PbFixed(10);
	int sf32 @PbFixed(11);
	long sf64 @PbFixed(12);
	bool flag @PbField(13);
	String text @PbField(14);
	char[] raw @PbField(15);
	Color color @PbField(16);
	bool has_item;
	Item item @PbField(17);
	float[] weights @PbField(18);
	int[] deltas @PbSint(19);
	String[] tags @PbField(20);
	char[][] blobs @PbField(21);
	Item[] items @PbField(22);
	Color[] palette @PbField(23);
	PayloadCase payload_case;
	union payload @PbOneof
	{
		String note @PbField(30);
		uint code @PbField(31);
		Item item @PbField(32);
	}
}

module grpc::codec_test @test;
import grpc::pb, grpc::codec_test_types;

fn void reflect_codec_all_types_roundtrip()
{
	char[3] raw_bytes = { 0xDE, 0xAD, 0xBE };
	char[2] blob_a = { 1, 2 };
	char[1] blob_b = { 9 };
	float[3] weights = { 0.5f, -1.25f, 3.0f };
	int[3] deltas = { -100, 0, 42 };
	String[2] tags = { "alpha", "beta" };
	char[][2] blobs = { blob_a[..], blob_b[..] };
	Item[2] items = { { .label = "a", .count = 1 }, { .label = "b", .count = -2 } };
	Color[2] palette = { COLOR_RED, COLOR_BLUE };

	KitchenSink src = {
		.d = -12.5,
		.f = 2.25f,
		.i32 = -7,
		.i64 = -9999999999L,
		.u32 = 4000000000u,
		.u64 = 0x1122334455667788uL,
		.s32 = -12345,
		.s64 = -98765432101L,
		.f32 = 0xCAFEBABEu,
		.f64 = 0x0123456789ABCDEFuL,
		.sf32 = -54321,
		.sf64 = -77777777777L,
		.flag = true,
		.text = "hello c3",
		.raw = raw_bytes[..],
		.color = COLOR_BLUE,
		.has_item = true,
		.item = { .label = "nested", .count = 99 },
		.weights = weights[..],
		.deltas = deltas[..],
		.tags = tags[..],
		.blobs = blobs[..],
		.items = items[..],
		.palette = palette[..],
		.payload_case = ITEM,
		.payload = { .item = { .label = "oneof-sub", .count = 7 } },
	};

	char[] wire = pb::marshal(mem, &src);
	defer if (wire.len > 0) alloc::free(mem, wire.ptr);

	KitchenSink dec = pb::decode{KitchenSink}(wire, mem)!!;
	defer pb::free_msg(mem, &dec);

	test::eq_approx(dec.d, -12.5, places: 6);
	test::eq_approx(dec.f, 2.25f, places: 5);
	test::eq(dec.i32, -7);
	test::eq(dec.i64, -9999999999L);
	test::eq(dec.u32, 4000000000u);
	test::eq(dec.u64, 0x1122334455667788uL);
	test::eq(dec.s32, -12345);
	test::eq(dec.s64, -98765432101L);
	test::eq(dec.f32, 0xCAFEBABEu);
	test::eq(dec.f64, 0x0123456789ABCDEFuL);
	test::eq(dec.sf32, -54321);
	test::eq(dec.sf64, -77777777777L);
	test::eq(dec.flag, true);
	test::eq(dec.text, "hello c3");
	test::eq(dec.raw.len, 3);
	test::eq(dec.raw[1], (char)0xAD);
	test::eq(dec.color, Color.COLOR_BLUE);
	test::eq(dec.has_item, true);
	test::eq(dec.item.label, "nested");
	test::eq(dec.item.count, 99);
	test::eq(dec.weights.len, 3);
	test::eq_approx(dec.weights[1], -1.25f, places: 5);
	test::eq(dec.deltas.len, 3);
	test::eq(dec.deltas[0], -100);
	test::eq(dec.deltas[2], 42);
	test::eq(dec.tags.len, 2);
	test::eq(dec.tags[1], "beta");
	test::eq(dec.blobs.len, 2);
	test::eq(dec.blobs[0][1], (char)2);
	test::eq(dec.blobs[1][0], (char)9);
	test::eq(dec.items.len, 2);
	test::eq(dec.items[0].label, "a");
	test::eq(dec.items[1].count, -2);
	test::eq(dec.palette.len, 2);
	test::eq(dec.palette[0], Color.COLOR_RED);
	test::eq(dec.palette[1], Color.COLOR_BLUE);
	test::eq(dec.payload_case, PayloadCase.ITEM);
	test::eq(dec.payload.item.label, "oneof-sub");
	test::eq(dec.payload.item.count, 7);
}

fn void reflect_codec_oneof_zero_and_overwrite()
{
	// Preserve active oneof branch even when value is zero.
	KitchenSink zero_oneof = {
		.payload_case = CODE,
		.payload = { .code = 0 },
	};
	char[] wire = pb::marshal(mem, &zero_oneof);
	defer if (wire.len > 0) alloc::free(mem, wire.ptr);
	KitchenSink dec = pb::decode{KitchenSink}(wire, mem)!!;
	defer pb::free_msg(mem, &dec);
	test::eq(dec.payload_case, PayloadCase.CODE);
	test::eq(dec.payload.code, 0u);

	// Overwriting an allocated oneof branch with another branch frees the first without leaking.
	PbEncoder enc;
	enc.init(mem);
	defer enc.free();
	enc.write_string(30, "first-branch", emit_default: true);
	enc.write_string(999, "unknown-skipped");
	enc.write_uint32(31, 77, emit_default: true);
	// Also test unpacked repeated sint32 elements (field 19).
	enc.write_sint32(19, -5, emit_default: true);
	enc.write_sint32(19, 8, emit_default: true);

	KitchenSink dec2 = pb::decode{KitchenSink}(enc.bytes(), mem)!!;
	defer pb::free_msg(mem, &dec2);
	test::eq(dec2.payload_case, PayloadCase.CODE);
	test::eq(dec2.payload.code, 77u);
	test::eq(dec2.deltas.len, 2);
	test::eq(dec2.deltas[0], -5);
	test::eq(dec2.deltas[1], 8);
}

fn void reflect_codec_truncated_error_cleans_up()
{
	PbEncoder enc;
	enc.init(mem);
	defer enc.free();
	enc.write_string(14, "allocated-before-error");
	// Append a truncated string field (field 20, len=100, only 1 byte follows).
	enc.write_tag(20, LEN);
	enc.write_varint(100);
	enc.write_varint(65);

	test::@error(pb::decode{KitchenSink}(enc.bytes(), mem), pb::TRUNCATED);
}

fn void reflect_codec_pure_scalar_and_presence_free_submsg()
{
	test::eq(pb::has_allocations(Vec2), false);
	test::eq(pb::has_allocations(Sprite), false);
	test::eq(pb::has_allocations(Item), true);

	Sprite s = { .pos = { .x = 1.5f, .y = -2.25f }, .id = 42 };
	char[] wire = pb::marshal(mem, &s);
	defer if (wire.len > 0) alloc::free(mem, wire.ptr);

	Sprite dec = pb::decode{Sprite}(wire, mem)!!;
	defer pb::free_msg(mem, &dec);
	test::eq(dec.id, 42u);
	test::eq_approx(dec.pos.x, 1.5f, places: 5);
	test::eq_approx(dec.pos.y, -2.25f, places: 5);
}
