<*
 RFC 7541 HPACK header compression encoder and decoder for HTTP/2.

 The encoder uses the 61-entry static table and literal-without-indexing so it
 maintains zero dynamic state. The decoder supports the full RFC 7541 format
 (static table, dynamic table, Huffman strings, and dynamic table size updates)
 so peers such as nghttp2, Go, or Envoy interoperate cleanly on the first flight.
*>
module grpc::h2;
import std::collections::list, std::io;

<* Failures returned while decoding an HPACK header block. *>
excuse
{
	HPACK_TRUNCATED,
	HPACK_INVALID_INDEX,
	HPACK_INTEGER_OVERFLOW,
	HPACK_TABLE_SIZE_ERROR,
}

<* One HTTP/2 header name/value pair. Ownership belongs to whoever allocated the strings. *>
struct Header
{
	String name;
	String value;
}

<* Default RFC 7541 dynamic table limit in bytes. *>
const sz DEFAULT_HEADER_TABLE_SIZE = 4096;

<* RFC 7541 §4.1 per-entry overhead in bytes. *>
const sz HPACK_ENTRY_OVERHEAD = 32;

<* RFC 7541 Appendix A static table (1-based index i is static_table[i - 1]). *>
Header[61] static_table @local = {
	{ ":authority", "" },
	{ ":method", "GET" },
	{ ":method", "POST" },
	{ ":path", "/" },
	{ ":path", "/index.html" },
	{ ":scheme", "http" },
	{ ":scheme", "https" },
	{ ":status", "200" },
	{ ":status", "204" },
	{ ":status", "206" },
	{ ":status", "304" },
	{ ":status", "400" },
	{ ":status", "404" },
	{ ":status", "500" },
	{ "accept-charset", "" },
	{ "accept-encoding", "gzip, deflate" },
	{ "accept-language", "" },
	{ "accept-ranges", "" },
	{ "accept", "" },
	{ "access-control-allow-origin", "" },
	{ "age", "" },
	{ "allow", "" },
	{ "authorization", "" },
	{ "cache-control", "" },
	{ "content-disposition", "" },
	{ "content-encoding", "" },
	{ "content-language", "" },
	{ "content-length", "" },
	{ "content-location", "" },
	{ "content-range", "" },
	{ "content-type", "" },
	{ "cookie", "" },
	{ "date", "" },
	{ "etag", "" },
	{ "expect", "" },
	{ "expires", "" },
	{ "from", "" },
	{ "host", "" },
	{ "if-match", "" },
	{ "if-modified-since", "" },
	{ "if-none-match", "" },
	{ "if-range", "" },
	{ "if-unmodified-since", "" },
	{ "last-modified", "" },
	{ "link", "" },
	{ "location", "" },
	{ "max-forwards", "" },
	{ "proxy-authenticate", "" },
	{ "proxy-authorization", "" },
	{ "range", "" },
	{ "referer", "" },
	{ "refresh", "" },
	{ "retry-after", "" },
	{ "server", "" },
	{ "set-cookie", "" },
	{ "strict-transport-security", "" },
	{ "transfer-encoding", "" },
	{ "user-agent", "" },
	{ "vary", "" },
	{ "via", "" },
	{ "www-authenticate", "" },
};

<* Stateful HPACK decoder owning its dynamic header table. *>
struct HpackDecoder
{
	<* Owns dynamic table storage and copied entry strings. *>
	Allocator allocator;
	<* FIFO dynamic entries: index 0 is oldest, last is newest (HPACK index 62). *>
	List {Header} dynamic;
	<* Current dynamic table byte size per RFC 7541 §4.1. *>
	sz dynamic_size;
	<* Active dynamic table byte limit. *>
	sz max_dynamic_size;
	<* Upper bound announced by local SETTINGS_HEADER_TABLE_SIZE. *>
	sz protocol_max_size;
}

<*
 Initialize an HPACK decoder. Call free() when done.

 @param [&inout] allocator : "Owns dynamic table entries"
 @param max_size : "Initial dynamic table byte limit"
*>
fn void HpackDecoder.init(&self, Allocator allocator, sz max_size = DEFAULT_HEADER_TABLE_SIZE)
{
	self.allocator = allocator;
	self.dynamic.init(allocator);
	self.dynamic_size = 0;
	self.max_dynamic_size = max_size;
	self.protocol_max_size = max_size;
}

<* Release all dynamic table entries and list memory. *>
fn void HpackDecoder.free(&self)
{
	foreach (&h : self.dynamic)
	{
		h.name.free(self.allocator);
		h.value.free(self.allocator);
	}
	self.dynamic.free();
	self.dynamic_size = 0;
}

<*
 Update the protocol upper bound when SETTINGS_HEADER_TABLE_SIZE changes.

 @param max_size : "New upper bound in bytes"
*>
fn void HpackDecoder.set_protocol_max_size(&self, sz max_size)
{
	self.protocol_max_size = max_size;
	if (self.max_dynamic_size > max_size)
	{
		self.max_dynamic_size = max_size;
		evict_dynamic(self, max_size);
	}
}

<* Evict oldest dynamic table entries until dynamic_size <= limit. *>
fn void evict_dynamic(HpackDecoder* d, sz limit) @local
{
	while (d.dynamic.len() > 0 && d.dynamic_size > limit)
	{
		Header oldest = d.dynamic[0];
		d.dynamic_size -= oldest.name.len + oldest.value.len + HPACK_ENTRY_OVERHEAD;
		oldest.name.free(d.allocator);
		oldest.value.free(d.allocator);
		d.dynamic.remove_at(0);
	}
}

<* Insert one entry into the dynamic table, evicting older entries as needed. *>
fn void insert_dynamic(HpackDecoder* d, String name, String value) @local
{
	sz entry_size = name.len + value.len + HPACK_ENTRY_OVERHEAD;
	if (entry_size > d.max_dynamic_size)
	{
		evict_dynamic(d, 0);
		return;
	}
	evict_dynamic(d, d.max_dynamic_size - entry_size);
	d.dynamic.push({
		.name = name.copy(d.allocator),
		.value = value.copy(d.allocator),
	});
	d.dynamic_size += entry_size;
}

<* Look up a 1-based HPACK index across static and dynamic tables. *>
fn Header? lookup_header(HpackDecoder* d, sz idx) @local
{
	if (idx <= 0) return HPACK_INVALID_INDEX~;
	if (idx <= static_table.len) return static_table[idx - 1];
	sz dyn_offset = idx - static_table.len - 1;
	if (dyn_offset >= d.dynamic.len()) return HPACK_INVALID_INDEX~;
	return d.dynamic[d.dynamic.len() - 1 - dyn_offset];
}

<* Decode an RFC 7541 §5.1 prefix integer starting at *pos. *>
fn sz? decode_int(char[] data, sz* pos, uint prefix_bits) @local
{
	if (*pos >= data.len) return HPACK_TRUNCATED~;
	uint mask = (1u << prefix_bits) - 1;
	ulong val = (ulong)(data[(*pos)++] & (char)mask);
	if (val < mask) return (sz)val;

	uint shift = 0;
	while (true)
	{
		if (*pos >= data.len) return HPACK_TRUNCATED~;
		char b = data[(*pos)++];
		if (shift >= 28) return HPACK_INTEGER_OVERFLOW~;
		val += (ulong)(b & 0x7F) << shift;
		if ((b & 0x80) == 0) return (sz)val;
		shift += 7;
	}
}

<* Decode an RFC 7541 §5.2 string literal (plain or Huffman) into out_alloc. *>
fn String? decode_string(char[] data, sz* pos, Allocator out_alloc) @local
{
	if (*pos >= data.len) return HPACK_TRUNCATED~;
	bool huffman = (data[*pos] & 0x80) != 0;
	sz len = decode_int(data, pos, 7)!;
	if (len < 0 || *pos + len > data.len) return HPACK_TRUNCATED~;
	char[] raw = data[*pos:len];
	*pos += len;

	if (!huffman) return ((String)raw).copy(out_alloc);

	DString ds;
	ds.init(out_alloc, len * 2);
	defer ds.free();
	huffman_decode(raw, &ds)!;
	return ds.copy_str(out_alloc);
}

<*
 Decode an HPACK header block, appending allocated Header entries to out.

 @param [in] block : "Encoded HPACK header block bytes"
 @param [&inout] out : "Destination list receiving decoded headers"
 @param [&inout] out_alloc : "Owns decoded header name/value strings"

 @return? HPACK_TRUNCATED, HPACK_INVALID_INDEX, HPACK_INTEGER_OVERFLOW, HPACK_TABLE_SIZE_ERROR, HUFFMAN_ERROR
*>
fn void? HpackDecoder.decode(&self, char[] block, List {Header}* out, Allocator out_alloc)
{
	sz pos = 0;
	bool allow_size_update = true;

	while (pos < block.len)
	{
		char b = block[pos];

		// 1xxxxxxx: Indexed Header Field (§6.1)
		if ((b & 0x80) != 0)
		{
			allow_size_update = false;
			sz idx = decode_int(block, &pos, 7)!;
			Header entry = lookup_header(self, idx)!;
			out.push({
				.name = entry.name.copy(out_alloc),
				.value = entry.value.copy(out_alloc),
			});
			continue;
		}

		// 001xxxxx: Dynamic Table Size Update (§6.3)
		if ((b & 0xE0) == 0x20)
		{
			if (!allow_size_update) return HPACK_TABLE_SIZE_ERROR~;
			sz new_size = decode_int(block, &pos, 5)!;
			if (new_size > self.protocol_max_size) return HPACK_TABLE_SIZE_ERROR~;
			self.max_dynamic_size = new_size;
			evict_dynamic(self, new_size);
			continue;
		}

		allow_size_update = false;

		// 01xxxxxx: Incremental Indexing (§6.2.1), 0000xxxx / 0001xxxx: Without/Never Indexing (§6.2.2-3)
		bool indexing = (b & 0xC0) == 0x40;
		uint prefix = indexing ? 6 : 4;
		sz name_idx = decode_int(block, &pos, prefix)!;

		String name;
		if (name_idx > 0)
		{
			Header entry = lookup_header(self, name_idx)!;
			name = entry.name.copy(out_alloc);
		}
		else
		{
			name = decode_string(block, &pos, out_alloc)!;
		}
		defer catch name.free(out_alloc);

		String value = decode_string(block, &pos, out_alloc)!;
		if (indexing) insert_dynamic(self, name, value);
		out.push({ .name = name, .value = value });
	}
}

<*
 Free all header strings inside a list and clear the list.

 @param [&inout] headers : "List of headers whose strings will be freed"
 @param [&inout] allocator : "Allocator that created the header strings"
*>
fn void free_headers(List {Header}* headers, Allocator allocator)
{
	foreach (&h : *headers)
	{
		h.name.free(allocator);
		h.value.free(allocator);
	}
	headers.clear();
}

<* Encode an RFC 7541 §5.1 prefix integer into out. *>
fn void encode_int(ByteWriter* out, sz val, char first_mask, uint prefix_bits) @local
{
	sz max_prefix = (sz)((1u << prefix_bits) - 1);
	if (val < max_prefix)
	{
		(void)out.write_byte(first_mask | (char)val);
		return;
	}
	(void)out.write_byte(first_mask | (char)max_prefix);
	val -= max_prefix;
	while (val >= 128)
	{
		(void)out.write_byte((char)((val & 0x7F) | 0x80));
		val >>= 7;
	}
	(void)out.write_byte((char)val);
}

<* Encode a plain (uncompressed) HPACK string literal. *>
fn void encode_string(ByteWriter* out, String s) @local
{
	encode_int(out, s.len, 0x00, 7);
	if (s.len > 0) (void)out.write((char[])s);
}

<*
 Encode one header into out using static-table lookup or literal-without-indexing.

 @param [&inout] out : "Destination ByteWriter"
 @param [in] name : "Lowercase HTTP/2 header name"
 @param [in] value : "Header value"
*>
fn void hpack_encode_header(ByteWriter* out, String name, String value)
{
	sz name_match = 0;
	foreach (i, entry : static_table)
	{
		if (entry.name == name)
		{
			if (entry.value == value)
			{
				encode_int(out, i + 1, 0x80, 7);
				return;
			}
			if (name_match == 0) name_match = i + 1;
		}
	}

	// Literal Header Field without Indexing (0000xxxx).
	if (name_match > 0)
	{
		encode_int(out, name_match, 0x00, 4);
	}
	else
	{
		(void)out.write_byte(0x00);
		encode_string(out, name);
	}
	encode_string(out, value);
}

<*
 Encode a slice of headers into an HPACK header block.

 @param [in] headers : "Headers to encode in order (pseudo-headers first)"
 @param [&inout] out : "Destination ByteWriter"
*>
fn void hpack_encode(Header[] headers, ByteWriter* out)
{
	foreach (h : headers) hpack_encode_header(out, h.name, h.value);
}
