<*
 Pure-C3 Proto3 code generator for grpc.c3l.

 Parses a proto3 `.proto` file and generates:
 - `<stem>_pb.c3`   : C3 0.8.x structs/constsets tagged with `@PbField`/`@PbSint`/`@PbFixed`/`@PbOneof`
                      and thin methods delegating to `grpc::pb` compile-time reflection macros
 - `<stem>_grpc.c3` : Service route constants and typed unary/bidi client helpers
 - `proto_gen.js`   : Zero-dependency ES module codec compatible with both fastjs and Node.js

 Run standalone:
   c3c compile-run tools/proto_gen.c3 -- path/to/schema.proto --c3-out gen/ --c3-module myschema
 Or build as a project target:
   c3c run proto-gen -- path/to/schema.proto --c3-out gen/ --c3-module myschema
 Or emit directly to stdout for C3 `$exec` compile-time codegen:
   $exec("proto_gen.c3", { "schema.proto", "--c3-stdout=pb", "--c3-module=myschema" });
*>
module proto_gen;
import std::collections::list, std::collections::map, std::io, std::io::file, std::io::path;

<* Failures returned while lexing, parsing, or running the code generator. *>
excuse
{
	SYNTAX_ERROR,
	UNSUPPORTED_SYNTAX,
	UNEXPECTED_EOF,
	INVALID_ARGS,
}

<* Metadata for every Proto3 scalar type across C3 and JS emitters. *>
enum ScalarKind : char (
	String proto_name,
	String c3_type,
	String c3_tag,
	String js_write,
	String js_read,
	String js_default,
	int js_wire,
	bool packable
)
{
	DOUBLE   { "double",   "double", "@PbField", "float64",  "float64",  "0",                 1, true  },
	FLOAT    { "float",    "float",  "@PbField", "float32",  "float32",  "0",                 5, true  },
	INT32    { "int32",    "int",    "@PbField", "varint64", "int32",    "0",                 0, true  },
	INT64    { "int64",    "long",   "@PbField", "varint64", "int64",    "0",                 0, true  },
	UINT32   { "uint32",   "uint",   "@PbField", "varint32", "uint32",   "0",                 0, true  },
	UINT64   { "uint64",   "ulong",  "@PbField", "varint64", "uint64",   "0",                 0, true  },
	SINT32   { "sint32",   "int",    "@PbSint",  "zigzag32", "sint32",   "0",                 0, true  },
	SINT64   { "sint64",   "long",   "@PbSint",  "zigzag64", "sint64",   "0",                 0, true  },
	FIXED32  { "fixed32",  "uint",   "@PbFixed", "fixed32",  "fixed32",  "0",                 5, true  },
	FIXED64  { "fixed64",  "ulong",  "@PbFixed", "fixed64",  "fixed64",  "0",                 1, true  },
	SFIXED32 { "sfixed32", "int",    "@PbFixed", "sfixed32", "sfixed32", "0",                 5, true  },
	SFIXED64 { "sfixed64", "long",   "@PbFixed", "fixed64",  "sfixed64", "0",                 1, true  },
	BOOL     { "bool",     "bool",   "@PbField", "varint32", "bool",     "false",             0, true  },
	STRING   { "string",   "String", "@PbField", "string",   "string",   "''",                2, false },
	BYTES    { "bytes",    "char[]", "@PbField", "bytes",    "bytes",    "new Uint8Array(0)", 2, false },
}

<*
 Look up a Proto3 scalar type by its .proto keyword name.

 @param [in] name : "Proto3 scalar type keyword (e.g. \"sint32\")"

 @return "Matching ScalarKind"
 @return? NOT_FOUND
*>
fn ScalarKind? find_scalar(String name)
{
	foreach (kind : ScalarKind::values)
	{
		if (kind.proto_name == name) return kind;
	}
	return NOT_FOUND~;
}

<* Lexical token kinds produced by the proto3 scanner. *>
enum TokenKind : char
{
	EOF,
	STRING,
	NUMBER,
	IDENT,
	PUNCT,
}

<* One lexical token borrowing its text directly from the input .proto source. *>
struct Token
{
	TokenKind kind;
	<* Borrowed slice into the original .proto source buffer. *>
	String text;
	<* 1-based source line number for diagnostics. *>
	sz line;
}

<* One named integer constant inside a proto3 enum. *>
struct EnumValue
{
	<* Borrowed from source. *>
	String name;
	int number;
}

<* Parsed proto3 enum declaration. *>
struct EnumDef
{
	<* Borrowed from source. *>
	String name;
	<* Owned by ProtoFile.allocator. *>
	List {EnumValue} values;
}

<* Parsed proto3 message or oneof field declaration. *>
struct FieldDef
{
	<* Borrowed from source. *>
	String name;
	<* Borrowed from source. *>
	String type_name;
	uint number;
	bool repeated;
	<* Non-empty when declared inside a oneof block. Borrowed from source. *>
	String oneof_group;
}

<* Parsed proto3 oneof group inside a message. *>
struct OneofDef
{
	<* Borrowed from source. *>
	String name;
	<* Owned by ProtoFile.allocator. *>
	List {FieldDef} fields;
}

<* Parsed proto3 message declaration. *>
struct MessageDef
{
	<* Borrowed from source. *>
	String name;
	<* Owned by ProtoFile.allocator. *>
	List {FieldDef} fields;
	<* Owned by ProtoFile.allocator. *>
	List {OneofDef} oneofs;
}

<* Parsed proto3 RPC method declaration inside a service. *>
struct RpcDef
{
	<* Borrowed from source. *>
	String name;
	<* Borrowed from source. *>
	String req_type;
	<* Borrowed from source. *>
	String resp_type;
	bool client_streaming;
	bool server_streaming;
}

<* Parsed proto3 service declaration. *>
struct ServiceDef
{
	<* Borrowed from source. *>
	String name;
	<* Owned by ProtoFile.allocator. *>
	List {RpcDef} rpcs;
}

<* Root AST for one parsed .proto file. String names borrow the source passed to parse_proto(). *>
struct ProtoFile
{
	<* Allocates all lists and lookup maps below. *>
	Allocator allocator;
	<* Package name from `package ...;`, or empty. Borrowed from source. *>
	String package;
	List {EnumDef} enums;
	List {MessageDef} messages;
	List {ServiceDef} services;
	<* Maps enum name to index in enums. *>
	HashMap {String, sz} enum_index;
	<* Maps message name to index in messages. *>
	HashMap {String, sz} msg_index;
}

<*
 Initialize an empty ProtoFile using allocator. Call free() when done.

 @param [&inout] allocator : "Owns all AST lists and lookup maps"
*>
fn void ProtoFile.init(&self, Allocator allocator)
{
	self.allocator = allocator;
	self.package = "";
	self.enums.init(allocator);
	self.messages.init(allocator);
	self.services.init(allocator);
	self.enum_index.init(allocator);
	self.msg_index.init(allocator);
}

<* Release all AST containers owned by this ProtoFile. *>
fn void ProtoFile.free(&self)
{
	foreach (&ed : self.enums) ed.values.free();
	self.enums.free();
	foreach (&md : self.messages)
	{
		md.fields.free();
		foreach (&od : md.oneofs) od.fields.free();
		md.oneofs.free();
	}
	self.messages.free();
	foreach (&sd : self.services) sd.rpcs.free();
	self.services.free();
	self.enum_index.free();
	self.msg_index.free();
}

<*
 Return true when name refers to an enum defined in this file.

 @param [in] name : "Enum type name to check"

 @return "True if defined in this ProtoFile"
*>
fn bool ProtoFile.has_enum(&self, String name) => self.enum_index.has_key(name);

<*
 Return true when name refers to a message defined in this file.

 @param [in] name : "Message type name to check"

 @return "True if defined in this ProtoFile"
*>
fn bool ProtoFile.has_msg(&self, String name) => self.msg_index.has_key(name);

<* Return true when c is a single-character proto3 punctuation token. *>
fn bool is_proto_punct(char c) @local
{
	switch (c)
	{
		case '{':
		case '}':
		case ';':
		case '=':
		case '(':
		case ')':
		case ',':
		case '<':
		case '>':
		case '[':
		case ']':
			return true;
		default:
			return false;
	}
}

<*
 Tokenize a proto3 source string into a list of tokens borrowing src.

 @param [in] src : "Proto3 source text; must outlive returned tokens"
 @param [&inout] allocator : "Owns the returned Token list"

 @return "List of tokens; caller calls free()"
 @return? SYNTAX_ERROR
*>
fn List {Token}? tokenize(String src, Allocator allocator)
{
	List {Token} tokens;
	tokens.init(allocator);
	defer catch tokens.free();

	sz pos = 0;
	sz line = 1;
	while (pos < src.len)
	{
		char c = src[pos];

		if (c.is_space())
		{
			if (c == '\n') line++;
			pos++;
			continue;
		}

		// Line comment: //...
		if (c == '/' && pos + 1 < src.len && src[pos + 1] == '/')
		{
			pos += 2;
			while (pos < src.len && src[pos] != '\n') pos++;
			continue;
		}

		// Block comment: /* ... */
		if (c == '/' && pos + 1 < src.len && src[pos + 1] == '*')
		{
			pos += 2;
			while (pos + 1 < src.len && !(src[pos] == '*' && src[pos + 1] == '/'))
			{
				if (src[pos] == '\n') line++;
				pos++;
			}
			if (pos + 1 >= src.len) return SYNTAX_ERROR~;
			pos += 2;
			continue;
		}

		// Quoted string literal: "..." or '...'
		if (c == '"' || c == '\'')
		{
			char quote = c;
			sz start = pos++;
			while (pos < src.len && src[pos] != quote)
			{
				if (src[pos] == '\\' && pos + 1 < src.len)
				{
					pos += 2;
					continue;
				}
				if (src[pos] == '\n') line++;
				pos++;
			}
			if (pos >= src.len) return SYNTAX_ERROR~;
			pos++;
			tokens.push({ .kind = STRING, .text = src[start..pos - 1], .line = line });
			continue;
		}

		// Number literal: -?(0x[0-9a-fA-F]+|\d+)
		if (c.is_digit() || (c == '-' && pos + 1 < src.len && src[pos + 1].is_digit()))
		{
			sz start = pos;
			if (c == '-') pos++;
			if (pos + 1 < src.len && src[pos] == '0' && (src[pos + 1] == 'x' || src[pos + 1] == 'X'))
			{
				pos += 2;
				sz hex_start = pos;
				while (pos < src.len && src[pos].is_xdigit()) pos++;
				if (pos == hex_start) return SYNTAX_ERROR~;
			}
			else
			{
				while (pos < src.len && src[pos].is_digit()) pos++;
			}
			tokens.push({ .kind = NUMBER, .text = src[start..pos - 1], .line = line });
			continue;
		}

		// Identifier or dotted package/type name: [A-Za-z_][A-Za-z0-9_.]*
		if (c.is_alpha() || c == '_')
		{
			sz start = pos++;
			while (pos < src.len && (src[pos].is_alnum() || src[pos] == '_' || src[pos] == '.')) pos++;
			tokens.push({ .kind = IDENT, .text = src[start..pos - 1], .line = line });
			continue;
		}

		if (is_proto_punct(c))
		{
			tokens.push({ .kind = PUNCT, .text = src[pos:1], .line = line });
			pos++;
			continue;
		}

		return SYNTAX_ERROR~;
	}

	return tokens;
}

<* Recursive-descent parser cursor over a borrowed Token slice. *>
struct Parser @local
{
	Token[] tokens;
	sz pos;
}

fn bool Parser.eof(&self) @inline => self.pos >= self.tokens.len;

fn Token Parser.peek(&self, sz offset = 0)
{
	if (self.pos + offset >= self.tokens.len) return (Token){ .kind = EOF, .text = "", .line = 0 };
	return self.tokens[self.pos + offset];
}

fn Token? Parser.next(&self)
{
	if (self.eof()) return UNEXPECTED_EOF~;
	return self.tokens[self.pos++];
}

fn void? Parser.expect(&self, String expected)
{
	Token tok = self.next()!;
	if (tok.text != expected) return SYNTAX_ERROR~;
}

fn void Parser.skip_options_brackets(&self)
{
	if (self.peek().text != "[") return;
	int depth = 0;
	while (!self.eof())
	{
		Token tok = self.tokens[self.pos++];
		if (tok.text == "[")
		{
			depth++;
		}
		else if (tok.text == "]")
		{
			depth--;
			if (depth == 0) return;
		}
	}
}

fn void Parser.skip_braced(&self)
{
	int depth = 1;
	while (!self.eof() && depth > 0)
	{
		Token tok = self.tokens[self.pos++];
		if (tok.text == "{")
		{
			depth++;
		}
		else if (tok.text == "}")
		{
			depth--;
		}
	}
}

fn void Parser.skip_statement(&self)
{
	while (!self.eof())
	{
		Token tok = self.tokens[self.pos++];
		if (tok.text == ";") return;
		if (tok.text == "{")
		{
			self.skip_braced();
			return;
		}
	}
}

fn EnumDef? Parser.parse_enum(&self, Allocator allocator)
{
	self.expect("enum")!;
	Token name = self.next()!;
	self.expect("{")!;

	EnumDef ed = { .name = name.text };
	ed.values.init(allocator);
	defer catch ed.values.free();

	while (!self.eof() && self.peek().text != "}")
	{
		String tok = self.peek().text;
		if (tok == "option" || tok == "reserved")
		{
			self.skip_statement();
			continue;
		}
		if (tok == ";")
		{
			(void)self.next();
			continue;
		}
		Token vname = self.next()!;
		self.expect("=")!;
		Token vnum = self.next()!;
		self.skip_options_brackets();
		self.expect(";")!;
		int num = vnum.text.to_int() ?? SYNTAX_ERROR~!;
		ed.values.push({ .name = vname.text, .number = num });
	}
	self.expect("}")!;
	return ed;
}

fn FieldDef? Parser.parse_field(&self, String oneof_group = "")
{
	bool repeated = false;
	if (self.peek().text == "repeated")
	{
		(void)self.next();
		repeated = true;
	}
	else if (self.peek().text == "optional")
	{
		(void)self.next();
	}
	Token ftype = self.next()!;
	Token fname = self.next()!;
	self.expect("=")!;
	Token fnum = self.next()!;
	self.skip_options_brackets();
	self.expect(";")!;
	int num = fnum.text.to_int() ?? SYNTAX_ERROR~!;
	if (num <= 0) return SYNTAX_ERROR~;
	return (FieldDef){
		.name = fname.text,
		.type_name = ftype.text,
		.number = (uint)num,
		.repeated = repeated,
		.oneof_group = oneof_group,
	};
}

fn MessageDef? Parser.parse_message(&self, Allocator allocator)
{
	self.expect("message")!;
	Token name = self.next()!;
	self.expect("{")!;

	MessageDef md = { .name = name.text };
	md.fields.init(allocator);
	md.oneofs.init(allocator);
	defer catch
	{
		md.fields.free();
		foreach (&od : md.oneofs) od.fields.free();
		md.oneofs.free();
	}

	while (!self.eof() && self.peek().text != "}")
	{
		String tok = self.peek().text;
		if (tok == "option" || tok == "reserved")
		{
			self.skip_statement();
		}
		else if (tok == ";")
		{
			(void)self.next();
		}
		else if (tok == "oneof")
		{
			(void)self.next();
			Token oname = self.next()!;
			self.expect("{")!;
			OneofDef od = { .name = oname.text };
			od.fields.init(allocator);
			defer catch od.fields.free();
			while (!self.eof() && self.peek().text != "}")
			{
				if (self.peek().text == "option")
				{
					self.skip_statement();
					continue;
				}
				od.fields.push(self.parse_field(oname.text)!);
			}
			self.expect("}")!;
			md.oneofs.push(od);
		}
		else
		{
			md.fields.push(self.parse_field()!);
		}
	}
	self.expect("}")!;
	return md;
}

fn ServiceDef? Parser.parse_service(&self, Allocator allocator)
{
	self.expect("service")!;
	Token name = self.next()!;
	self.expect("{")!;

	ServiceDef sd = { .name = name.text };
	sd.rpcs.init(allocator);
	defer catch sd.rpcs.free();

	while (!self.eof() && self.peek().text != "}")
	{
		String tok = self.peek().text;
		if (tok == "option")
		{
			self.skip_statement();
			continue;
		}
		if (tok == ";")
		{
			(void)self.next();
			continue;
		}
		self.expect("rpc")!;
		Token rname = self.next()!;
		self.expect("(")!;
		bool cstream = false;
		if (self.peek().text == "stream")
		{
			(void)self.next();
			cstream = true;
		}
		Token req_type = self.next()!;
		self.expect(")")!;
		self.expect("returns")!;
		self.expect("(")!;
		bool sstream = false;
		if (self.peek().text == "stream")
		{
			(void)self.next();
			sstream = true;
		}
		Token resp_type = self.next()!;
		self.expect(")")!;
		if (self.peek().text == "{")
		{
			(void)self.next();
			self.skip_braced();
		}
		else
		{
			self.expect(";")!;
		}
		sd.rpcs.push({
			.name = rname.text,
			.req_type = req_type.text,
			.resp_type = resp_type.text,
			.client_streaming = cstream,
			.server_streaming = sstream,
		});
	}
	self.expect("}")!;
	return sd;
}

<*
 Parse a proto3 source string into a ProtoFile AST.

 @param [in] src : "Proto3 source text; must outlive the returned ProtoFile"
 @param [&inout] allocator : "Owns all AST containers inside the returned ProtoFile"

 @return "Parsed ProtoFile; caller calls free()"
 @return? SYNTAX_ERROR, UNSUPPORTED_SYNTAX, UNEXPECTED_EOF
*>
fn ProtoFile? parse_proto(String src, Allocator allocator)
{
	List {Token} tokens = tokenize(src, allocator)!;
	defer tokens.free();

	ProtoFile pf;
	pf.init(allocator);
	defer catch pf.free();

	Parser p = { .tokens = tokens.array_view(), .pos = 0 };
	while (!p.eof())
	{
		String kw = p.peek().text;
		switch (kw)
		{
			case "syntax":
				(void)p.next();
				p.expect("=")!;
				Token ver = p.next()!;
				if (!ver.text.contains("proto3")) return UNSUPPORTED_SYNTAX~;
				p.expect(";")!;
			case "package":
				(void)p.next();
				Token pkg = p.next()!;
				pf.package = pkg.text;
				p.expect(";")!;
			case "enum":
				EnumDef ed = p.parse_enum(allocator)!;
				sz idx = pf.enums.len();
				pf.enums.push(ed);
				pf.enum_index.set(ed.name, idx);
			case "message":
				MessageDef md = p.parse_message(allocator)!;
				sz idx = pf.messages.len();
				pf.messages.push(md);
				pf.msg_index.set(md.name, idx);
			case "service":
				pf.services.push(p.parse_service(allocator)!);
			case "option":
			case "import":
				p.skip_statement();
			case ";":
				(void)p.next();
			default:
				return SYNTAX_ERROR~;
		}
	}

	return pf;
}

<*
 Emit an indented `{ ... }` block, automatically writing the closing brace via defer.

 @param [&inout] out : "Destination string builder"
 @param [in] ind : "Leading indentation string for the braces"
*>
macro void @brace_block(DString* out, String ind; @body())
{
	out.appendf("%s{\n", ind);
	defer out.appendf("%s}\n", ind);
	@body();
}

<* Emit a C3 type name for a proto3 field type (scalar, enum, or message). *>
fn String c3_field_type(String proto_type) @local
{
	if (try sc = find_scalar(proto_type)) return sc.c3_type;
	return proto_type;
}

<* Emit the `@PbField`/`@PbSint`/`@PbFixed` tag attribute name for a proto3 field type. *>
fn String c3_field_tag(String proto_type) @local
{
	if (try sc = find_scalar(proto_type)) return sc.c3_tag;
	return "@PbField";
}

<* DFS helper ordering embedded submessages before parents. *>
fn void visit_topo(ProtoFile* pf, sz idx, bool[] visited, List {sz}* ordered) @local
{
	if (visited[idx]) return;
	visited[idx] = true;

	MessageDef* m = pf.messages.get_ref(idx);
	foreach (&f : m.fields)
	{
		if (f.repeated) continue;
		if (try dep = pf.msg_index.get(f.type_name)) visit_topo(pf, dep, visited, ordered);
	}
	foreach (&o : m.oneofs)
	{
		foreach (&f : o.fields)
		{
			if (try dep = pf.msg_index.get(f.type_name)) visit_topo(pf, dep, visited, ordered);
		}
	}
	ordered.push(idx);
}

<* Return message indices sorted so embedded submessages precede parent structs. *>
fn List {sz} topo_sort_messages(ProtoFile* pf, Allocator allocator) @local
{
	List {sz} ordered;
	ordered.init(allocator, pf.messages.len());
	if (pf.messages.len() == 0) return ordered;

	bool[] visited = alloc::new_array(allocator, bool, pf.messages.len());
	defer alloc::free(allocator, visited.ptr);

	for (sz i = 0; i < pf.messages.len(); i++)
	{
		visit_topo(pf, i, visited, &ordered);
	}
	return ordered;
}

<* Extract the base filename (after the last '/' or '\') as a borrowed slice. *>
fn String base_filename(String file_path) @local
{
	sz start = 0;
	foreach (i, c : file_path)
	{
		if (c == '/' || c == '\\') start = i + 1;
	}
	return file_path[start..];
}

<* Extract the filename stem (without directory or final extension) as a borrowed slice. *>
fn String file_stem(String file_path) @local
{
	String base = base_filename(file_path);
	for (sz i = base.len - 1; i > 0; i--)
	{
		if (base[i] == '.') return base[:i];
	}
	return base;
}

<*
 Generate `<stem>_pb.c3` containing tagged C3 0.8.x types and thin methods backed by `grpc::pb`.

 @param [&in] pf : "Parsed ProtoFile AST"
 @param [in] module_name : "C3 module path (e.g. \"echo_gen::pb\")"
 @param [in] proto_path : "Source .proto path used in the file header comment"
 @param [&inout] allocator : "Owns the returned generated source string"
 @param include_header : "Emit module and import header (set false for inline $exec inclusion)"

 @return "Generated C3 source text; caller frees via free(allocator)"
*>
fn String gen_c3_pb(ProtoFile* pf, String module_name, String proto_path, Allocator allocator, bool include_header = true) => @pool()
{
	DString out;
	out.tinit(4096);

	if (include_header)
	{
		out.append("<*\n");
		out.appendf(" Generated Protobuf v3 types and codecs from %s.\n", base_filename(proto_path));
		out.append(" Do not edit by hand; regenerate with tools/proto_gen.c3.\n");
		out.append("*>\n");
		out.appendf("module %s;\n", module_name);
		out.append("import grpc::pb;\n\n");
	}

	// Proto3 open wire enums as constset : inline int.
	foreach (&ed : pf.enums)
	{
		out.appendf("<* Protobuf enum %s. *>\n", ed.name);
		out.appendf("constset %s : inline int\n", ed.name);
		@brace_block(&out, "")
		{
			foreach (&ev : ed.values)
			{
				out.appendf("\t%s = %d,\n", ev.name, ev.number);
			}
		};
		out.append_char('\n');
	}

	List {sz} order = topo_sort_messages(pf, tmem);

	// Oneof discriminant enums and message structs.
	foreach (idx : order)
	{
		MessageDef* m = pf.messages.get_ref(idx);
		foreach (&o : m.oneofs)
		{
			String case_enum = string::tformat("%s%sCase", m.name, o.name.snake_to_pascal_copy(tmem));
			out.appendf("<* Active branch discriminant for %s.%s. *>\n", m.name, o.name);
			out.appendf("enum %s : char\n", case_enum);
			@brace_block(&out, "")
			{
				out.append("\tNONE,\n");
				foreach (&f : o.fields)
				{
					out.appendf("\t%s,\n", f.name.to_upper_tcopy());
				}
			};
			out.append_char('\n');
		}

		out.appendf("<* Protobuf message %s. *>\n", m.name);
		out.appendf("struct %s\n", m.name);
		@brace_block(&out, "")
		{
			foreach (&f : m.fields)
			{
				String ct = c3_field_type(f.type_name);
				String tag = c3_field_tag(f.type_name);
				if (f.repeated)
				{
					out.appendf("\t%s[] %s %s(%d);\n", ct, f.name, tag, f.number);
				}
				else if (pf.has_msg(f.type_name))
				{
					out.appendf("\tbool has_%s;\n", f.name);
					out.appendf("\t%s %s %s(%d);\n", ct, f.name, tag, f.number);
				}
				else
				{
					out.appendf("\t%s %s %s(%d);\n", ct, f.name, tag, f.number);
				}
			}
			foreach (&o : m.oneofs)
			{
				String case_enum = string::tformat("%s%sCase", m.name, o.name.snake_to_pascal_copy(tmem));
				out.appendf("\t%s %s_case;\n", case_enum, o.name);
				out.appendf("\tunion %s @PbOneof\n", o.name);
				@brace_block(&out, "\t")
				{
					foreach (&f : o.fields)
					{
						String ct = c3_field_type(f.type_name);
						String tag = c3_field_tag(f.type_name);
						out.appendf("\t\t%s %s %s(%d);\n", ct, f.name, tag, f.number);
					}
				};
			}
		};
		out.append_char('\n');
	}

	// Thin methods forwarding to grpc::pb compile-time reflection macros.
	foreach (idx : order)
	{
		MessageDef* m = pf.messages.get_ref(idx);
		String snake = m.name.pascal_to_snake_copy(tmem);

		out.append("<*\n");
		out.appendf(" Release all strings, byte slices, and repeated slices owned by %s.\n\n", m.name);
		out.append(" @param [&inout] allocator : \"Allocator passed to decode()\"\n");
		out.append("*>\n");
		out.appendf("fn void %s.free(&self, Allocator allocator) => pb::free_msg(allocator, self);\n\n", m.name);

		out.append("<*\n");
		out.appendf(" Encode %s into enc in Protobuf v3 binary format.\n\n", m.name);
		out.append(" @param [&inout] enc : \"Destination PbEncoder\"\n");
		out.append("*>\n");
		out.appendf("fn void %s.encode(&self, PbEncoder* enc) => pb::encode(enc, self);\n\n", m.name);

		out.append("<*\n");
		out.appendf(" Serialize %s into a freshly allocated byte slice.\n\n", m.name);
		out.append(" @param [&inout] allocator : \"Owns the returned byte slice\"\n\n");
		out.append(" @return \"Encoded Protobuf wire bytes; caller frees via alloc::free(allocator, bytes.ptr)\"\n");
		out.append("*>\n");
		out.appendf("fn char[] %s.marshal(&self, Allocator allocator) => pb::marshal(allocator, self);\n\n", m.name);

		out.append("<*\n");
		out.appendf(" Decode %s from Protobuf v3 wire bytes.\n\n", m.name);
		out.append(" @param [in] data : \"Wire bytes to parse\"\n");
		out.append(" @param [&inout] allocator : \"Owns decoded strings, byte slices, and repeated slices\"\n\n");
		out.appendf(" @return \"Decoded %s; caller calls free(allocator)\"\n", m.name);
		out.append(" @return? pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED\n");
		out.append("*>\n");
		out.appendf("fn %s? decode_%s(char[] data, Allocator allocator) => pb::decode{%s}(data, allocator);\n\n",
			m.name, snake, m.name);
	}

	// Trim trailing extra blank line to match clean POSIX file ending.
	String view = out.str_view();
	if (view.len > 0 && view[^1] == '\n') view = view[:view.len - 1];
	return view.copy(allocator);
}

<*
 Generate `<stem>_grpc.c3` containing service route constants and typed client helpers.

 @param [&in] pf : "Parsed ProtoFile AST"
 @param [in] pb_module : "C3 module path holding the generated Protobuf messages"
 @param [in] grpc_module : "C3 module path for the generated gRPC stubs"
 @param [in] proto_path : "Source .proto path used in the file header comment"
 @param [&inout] allocator : "Owns the returned generated source string"
 @param include_header : "Emit module and import header (set false for inline $exec inclusion)"

 @return "Generated C3 source text; caller frees via free(allocator)"
*>
fn String gen_c3_grpc(
	ProtoFile* pf,
	String pb_module,
	String grpc_module,
	String proto_path,
	Allocator allocator,
	bool include_header = true
) => @pool()
{
	DString out;
	out.tinit(2048);

	if (include_header)
	{
		out.append("<*\n");
		out.appendf(" Generated gRPC service route constants and client helpers from %s.\n", base_filename(proto_path));
		out.append(" Do not edit by hand; regenerate with tools/proto_gen.c3.\n");
		out.append("*>\n");
		out.appendf("module %s;\n", grpc_module);
		out.appendf("import grpc, grpc::h2, grpc::pb, %s;\n\n", pb_module);
	}

	String pkg_prefix = pf.package.len > 0 ? string::tformat("%s.", pf.package) : "";
	foreach (&svc : pf.services)
	{
		String svc_upper = svc.name.pascal_to_snake_copy(tmem).to_upper_tcopy();
		foreach (&rpc : svc.rpcs)
		{
			String rpc_upper = rpc.name.pascal_to_snake_copy(tmem).to_upper_tcopy();
			out.appendf("<* Full gRPC method path for %s.%s. *>\n", svc.name, rpc.name);
			out.appendf("const String %s_%s = \"/%s%s/%s\";\n", svc_upper, rpc_upper, pkg_prefix, svc.name, rpc.name);
		}
		out.append_char('\n');
	}

	foreach (&svc : pf.services)
	{
		String svc_snake = svc.name.pascal_to_snake_copy(tmem);
		String svc_upper = svc_snake.to_upper_tcopy();
		foreach (&rpc : svc.rpcs)
		{
			String rpc_snake = rpc.name.pascal_to_snake_copy(tmem);
			String cname = string::tformat("%s_%s", svc_upper, rpc_snake.to_upper_tcopy());
			String fn_name = string::tformat("%s_%s", svc_snake, rpc_snake);

			if (!rpc.client_streaming && !rpc.server_streaming)
			{
				out.append("<*\n");
				out.appendf(" Call unary RPC %s.%s.\n\n", svc.name, rpc.name);
				out.append(" @param [&inout] client : \"Connected GrpcClient\"\n");
				out.append(" @param [&in] req : \"Request message to encode\"\n");
				out.append(" @param [&inout] allocator : \"Owns decoded response allocations\"\n");
				out.append(" @param timeout_ms : \"RPC deadline in milliseconds\"\n\n");
				out.appendf(" @return \"Decoded %s; caller calls free(allocator)\"\n", rpc.resp_type);
				out.append(" @return? grpc::RPC_STATUS_ERROR, grpc::CONNECTION_CLOSED, grpc::TIMEOUT, grpc::COMPRESSION_UNSUPPORTED, grpc::MESSAGE_TOO_LARGE, pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED\n");
				out.append("*>\n");
				out.appendf("fn %s? %s(GrpcClient* client, %s* req, Allocator allocator, long timeout_ms = 5000)\n",
					rpc.resp_type, fn_name, rpc.req_type);
				@brace_block(&out, "")
				{
					out.appendf("\treturn grpc::unary_call{%s, %s}(client, %s, req, allocator, timeout_ms);\n",
						rpc.req_type, rpc.resp_type, cname);
				};
				out.append_char('\n');
			}
			else if (rpc.client_streaming && rpc.server_streaming)
			{
				out.append("<*\n");
				out.appendf(" Open bidirectional stream %s.%s.\n\n", svc.name, rpc.name);
				out.append(" @param [&inout] client : \"Connected GrpcClient\"\n\n");
				out.append(" @return \"HTTP/2 StreamId for send_message/recv_message\"\n");
				out.append(" @return? grpc::CONNECTION_CLOSED\n");
				out.append("*>\n");
				out.appendf("fn StreamId? open_%s(GrpcClient* client)\n", fn_name);
				@brace_block(&out, "")
				{
					out.appendf("\treturn client.open_bidi(%s);\n", cname);
				};
				out.append_char('\n');
			}
		}
	}

	String view = out.str_view();
	if (view.len > 0 && view[^1] == '\n') view = view[:view.len - 1];
	return view.copy(allocator);
}

<* Embedded zero-dependency ES module runtime compatible with fastjs and Node.js. *>
const String JS_RUNTIME = `// Generated Protobuf v3 codec & gRPC paths (zero-dependency, fastjs + Node.js compatible).
// Avoids BigInt and TextEncoder/TextDecoder so it runs identically in three.c3 (fastjs) and Node.js.

class PbWriter {
	constructor(cap = 64) {
		this.buf = new Uint8Array(cap);
		this.dv = new DataView(this.buf.buffer);
		this.pos = 0;
	}
	grow(need) {
		if (this.pos + need <= this.buf.length) return;
		let cap = this.buf.length;
		while (cap < this.pos + need) cap *= 2;
		const next = new Uint8Array(cap);
		next.set(this.buf.subarray(0, this.pos));
		this.buf = next;
		this.dv = new DataView(this.buf.buffer);
	}
	u8(b) { this.grow(1); this.buf[this.pos++] = b & 0xFF; }
	varint32(v) {
		v = v >>> 0;
		this.grow(5);
		while (v >= 0x80) {
			this.buf[this.pos++] = (v & 0x7F) | 0x80;
			v >>>= 7;
		}
		this.buf[this.pos++] = v;
	}
	varint64(val) {
		// Handles signed negative and unsigned up to 2^53-1 without BigInt.
		let neg = val < 0;
		let lo, hi;
		if (neg) {
			const abs = -val;
			lo = (abs % 0x100000000) >>> 0;
			hi = Math.floor(abs / 0x100000000) >>> 0;
			// Two's complement 64-bit negation: (~lo + 1), (~hi + carry)
			lo = ((~lo) + 1) >>> 0;
			hi = ((~hi) + (lo === 0 ? 1 : 0)) >>> 0;
		} else {
			lo = (val % 0x100000000) >>> 0;
			hi = Math.floor(val / 0x100000000) >>> 0;
		}
		this.grow(10);
		while (hi > 0 || lo >= 0x80) {
			this.buf[this.pos++] = (lo & 0x7F) | 0x80;
			lo = ((lo >>> 7) | (hi << 25)) >>> 0;
			hi = hi >>> 7;
		}
		this.buf[this.pos++] = lo;
	}
	zigzag32(v) { this.varint32(((v << 1) ^ (v >> 31)) >>> 0); }
	zigzag64(v) { this.varint64(v < 0 ? (-v * 2 - 1) : (v * 2)); }
	tag(field, wire) { this.varint32((field << 3) | wire); }
	fixed32(v) { this.grow(4); this.dv.setUint32(this.pos, v >>> 0, true); this.pos += 4; }
	sfixed32(v) { this.grow(4); this.dv.setInt32(this.pos, v | 0, true); this.pos += 4; }
	float32(v) { this.grow(4); this.dv.setFloat32(this.pos, v, true); this.pos += 4; }
	float64(v) { this.grow(8); this.dv.setFloat64(this.pos, v, true); this.pos += 8; }
	fixed64(v) {
		const lo = (v % 0x100000000) >>> 0;
		const hi = Math.floor(v / 0x100000000) >>> 0;
		this.grow(8);
		this.dv.setUint32(this.pos, lo, true);
		this.dv.setUint32(this.pos + 4, hi, true);
		this.pos += 8;
	}
	bytes(arr) {
		this.varint32(arr.length);
		this.grow(arr.length);
		this.buf.set(arr, this.pos);
		this.pos += arr.length;
	}
	string(str) {
		const enc = utf8Encode(str);
		this.bytes(enc);
	}
	finish() { return this.buf.slice(0, this.pos); }
}

class PbReader {
	constructor(bytes) {
		this.buf = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
		this.dv = new DataView(this.buf.buffer, this.buf.byteOffset, this.buf.byteLength);
		this.pos = 0;
		this.end = this.buf.length;
	}
	eof() { return this.pos >= this.end; }
	varintParts() {
		let lo = 0, hi = 0, shift = 0;
		for (let i = 0; i < 10; i++) {
			if (this.pos >= this.end) throw new Error('protobuf truncated varint');
			const b = this.buf[this.pos++];
			const v = b & 0x7F;
			if (shift < 28) {
				lo = (lo | (v << shift)) >>> 0;
			} else if (shift === 28) {
				lo = (lo | ((v & 0x0F) << 28)) >>> 0;
				hi = (hi | (v >>> 4)) >>> 0;
			} else {
				hi = (hi | (v << (shift - 32))) >>> 0;
			}
			if ((b & 0x80) === 0) return [lo >>> 0, hi >>> 0];
			shift += 7;
		}
		throw new Error('protobuf invalid varint');
	}
	uint32() { return this.varintParts()[0] >>> 0; }
	int32() { return this.varintParts()[0] | 0; }
	uint64() { const [lo, hi] = this.varintParts(); return hi * 0x100000000 + lo; }
	int64() {
		const [lo, hi] = this.varintParts();
		if (hi & 0x80000000) {
			const nlo = ((~lo) + 1) >>> 0;
			const nhi = ((~hi) + (nlo === 0 ? 1 : 0)) >>> 0;
			return -(nhi * 0x100000000 + nlo);
		}
		return hi * 0x100000000 + lo;
	}
	sint32() { const v = this.uint32(); return (v >>> 1) ^ -(v & 1); }
	sint64() {
		const v = this.uint64();
		return (v % 2 === 1) ? -((v + 1) / 2) : (v / 2);
	}
	bool() { const [lo, hi] = this.varintParts(); return lo !== 0 || hi !== 0; }
	fixed32() { const v = this.dv.getUint32(this.pos, true); this.pos += 4; return v; }
	sfixed32() { const v = this.dv.getInt32(this.pos, true); this.pos += 4; return v; }
	float32() { const v = this.dv.getFloat32(this.pos, true); this.pos += 4; return v; }
	float64() { const v = this.dv.getFloat64(this.pos, true); this.pos += 8; return v; }
	fixed64() {
		const lo = this.dv.getUint32(this.pos, true);
		const hi = this.dv.getUint32(this.pos + 4, true);
		this.pos += 8;
		return hi * 0x100000000 + lo;
	}
	sfixed64() {
		const lo = this.dv.getUint32(this.pos, true);
		const hi = this.dv.getInt32(this.pos + 4, true);
		this.pos += 8;
		return hi * 0x100000000 + lo;
	}
	bytes() {
		const len = this.uint32();
		if (this.pos + len > this.end) throw new Error('protobuf truncated bytes');
		const out = this.buf.slice(this.pos, this.pos + len);
		this.pos += len;
		return out;
	}
	string() {
		const len = this.uint32();
		if (this.pos + len > this.end) throw new Error('protobuf truncated string');
		const s = utf8Decode(this.buf, this.pos, this.pos + len);
		this.pos += len;
		return s;
	}
	subreader() {
		const len = this.uint32();
		if (this.pos + len > this.end) throw new Error('protobuf truncated submessage');
		const sub = new PbReader(this.buf.subarray(this.pos, this.pos + len));
		this.pos += len;
		return sub;
	}
	skip(wire) {
		if (wire === 0) { this.varintParts(); return; }
		if (wire === 1) { this.pos += 8; return; }
		if (wire === 2) { const len = this.uint32(); this.pos += len; return; }
		if (wire === 5) { this.pos += 4; return; }
		throw new Error('protobuf unsupported wire type ' + wire);
	}
}

function utf8Encode(str) {
	const out = [];
	for (let i = 0; i < str.length; i++) {
		let cp = str.charCodeAt(i);
		if (cp >= 0xD800 && cp <= 0xDBFF && i + 1 < str.length) {
			const lo = str.charCodeAt(++i);
			cp = ((cp - 0xD800) << 10) + (lo - 0xDC00) + 0x10000;
		}
		if (cp < 0x80) out.push(cp);
		else if (cp < 0x800) out.push(0xC0 | (cp >> 6), 0x80 | (cp & 0x3F));
		else if (cp < 0x10000) out.push(0xE0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F));
		else out.push(0xF0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3F), 0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F));
	}
	return new Uint8Array(out);
}

function utf8Decode(buf, start, end) {
	let out = '';
	let i = start;
	while (i < end) {
		const b0 = buf[i++];
		if (b0 < 0x80) {
			out += String.fromCharCode(b0);
		} else if ((b0 & 0xE0) === 0xC0 && i < end) {
			const cp = ((b0 & 0x1F) << 6) | (buf[i++] & 0x3F);
			out += String.fromCharCode(cp);
		} else if ((b0 & 0xF0) === 0xE0 && i + 1 < end) {
			const cp = ((b0 & 0x0F) << 12) | ((buf[i++] & 0x3F) << 6) | (buf[i++] & 0x3F);
			out += String.fromCharCode(cp);
		} else if ((b0 & 0xF8) === 0xF0 && i + 2 < end) {
			let cp = ((b0 & 0x07) << 18) | ((buf[i++] & 0x3F) << 12) | ((buf[i++] & 0x3F) << 6) | (buf[i++] & 0x3F);
			cp -= 0x10000;
			out += String.fromCharCode(0xD800 + (cp >> 10), 0xDC00 + (cp & 0x3FF));
		}
	}
	return out;
}
`;

fn String js_default_value(ProtoFile* pf, FieldDef* f) @local
{
	if (f.repeated) return "[]";
	if (pf.has_msg(f.type_name)) return "null";
	if (try sc = find_scalar(f.type_name)) return sc.js_default;
	return "0";
}

fn void emit_js_write_field(DString* out, ProtoFile* pf, FieldDef* f, String expr, bool emit_default, String ind) @local
{
	String ft = f.type_name;
	if (f.repeated)
	{
		out.appendf("%sif (%s && %s.length > 0) {\n", ind, expr, expr);
		if (pf.has_msg(ft))
		{
			out.appendf("%s\tfor (let i = 0; i < %s.length; i++) {\n", ind, expr);
			out.appendf("%s\t\tconst sub = encode%s(%s[i]);\n", ind, ft, expr);
			out.appendf("%s\t\tw.tag(%d, 2); w.bytes(sub);\n", ind, f.number);
			out.appendf("%s\t}\n", ind);
		}
		else if (pf.has_enum(ft))
		{
			out.appendf("%s\tconst pw = new PbWriter(%s.length * 4);\n", ind, expr);
			out.appendf("%s\tfor (let i = 0; i < %s.length; i++) pw.varint64(%s[i] ? (%s[i]) : 0);\n",
				ind, expr, expr, expr);
			out.appendf("%s\tw.tag(%d, 2); w.bytes(pw.finish());\n", ind, f.number);
		}
		else if (try sc = find_scalar(ft))
		{
			if (sc.packable)
			{
				String elem_val = sc == BOOL ? "1" : string::tformat("%s[i]", expr);
				out.appendf("%s\tconst pw = new PbWriter(%s.length * 4);\n", ind, expr);
				out.appendf("%s\tfor (let i = 0; i < %s.length; i++) pw.%s(%s[i] ? (%s) : 0);\n",
					ind, expr, sc.js_write, expr, elem_val);
				out.appendf("%s\tw.tag(%d, 2); w.bytes(pw.finish());\n", ind, f.number);
			}
			else
			{
				out.appendf("%s\tfor (let i = 0; i < %s.length; i++) { w.tag(%d, 2); w.%s(%s[i]); }\n",
					ind, expr, f.number, sc.js_write, expr);
			}
		}
		out.appendf("%s}\n", ind);
		return;
	}

	if (pf.has_msg(ft))
	{
		out.appendf("%sif (%s != null) { const sub = encode%s(%s); w.tag(%d, 2); w.bytes(sub); }\n",
			ind, expr, ft, expr, f.number);
		return;
	}

	String present = string::tformat("%s !== undefined && %s !== null", expr, expr);
	if (pf.has_enum(ft))
	{
		String cond = emit_default ? present : expr;
		out.appendf("%sif (%s) { w.tag(%d, 0); w.varint64(%s | 0); }\n", ind, cond, f.number, expr);
		return;
	}

	if (try sc = find_scalar(ft))
	{
		switch (sc)
		{
			case BOOL:
				String cond = emit_default ? present : expr;
				out.appendf("%sif (%s) { w.tag(%d, 0); w.varint32(%s ? 1 : 0); }\n", ind, cond, f.number, expr);
			case STRING:
				String cond = emit_default ? present : string::tformat("%s && %s.length > 0", expr, expr);
				out.appendf("%sif (%s) { w.tag(%d, 2); w.string(%s); }\n", ind, cond, f.number, expr);
			case BYTES:
				String cond = emit_default ? present : string::tformat("%s && %s.length > 0", expr, expr);
				out.appendf("%sif (%s) { w.tag(%d, 2); w.bytes(%s); }\n", ind, cond, f.number, expr);
			default:
				String cond = emit_default ? present : expr;
				out.appendf("%sif (%s) { w.tag(%d, %d); w.%s(%s); }\n",
					ind, cond, f.number, sc.js_wire, sc.js_write, expr);
		}
	}
}

fn void emit_js_read_field(DString* out, ProtoFile* pf, FieldDef* f, String ind) @local
{
	String ft = f.type_name;
	if (f.repeated)
	{
		if (pf.has_msg(ft))
		{
			out.appendf("%smsg.%s.push(decode%s(r.bytes()));\n", ind, f.name, ft);
		}
		else if (pf.has_enum(ft))
		{
			out.appendf("%sif (wire === 2) { const sr = r.subreader(); while (!sr.eof()) msg.%s.push(sr.int32()); }\n",
				ind, f.name);
			out.appendf("%selse { msg.%s.push(r.int32()); }\n", ind, f.name);
		}
		else if (try sc = find_scalar(ft))
		{
			if (sc.packable)
			{
				out.appendf("%sif (wire === 2) { const sr = r.subreader(); while (!sr.eof()) msg.%s.push(sr.%s()); }\n",
					ind, f.name, sc.js_read);
				out.appendf("%selse { msg.%s.push(r.%s()); }\n", ind, f.name, sc.js_read);
			}
			else
			{
				out.appendf("%smsg.%s.push(r.%s());\n", ind, f.name, sc.js_read);
			}
		}
		return;
	}

	if (pf.has_msg(ft))
	{
		out.appendf("%smsg.%s = decode%s(r.bytes());\n", ind, f.name, ft);
	}
	else if (pf.has_enum(ft))
	{
		out.appendf("%smsg.%s = r.int32();\n", ind, f.name);
	}
	else if (try sc = find_scalar(ft))
	{
		out.appendf("%smsg.%s = r.%s();\n", ind, f.name, sc.js_read);
	}
}

<*
 Generate zero-dependency ES module JS codec (fastjs and Node.js compatible).

 @param [&in] pf : "Parsed ProtoFile AST"
 @param [&inout] allocator : "Owns the returned generated JS source string"

 @return "Generated ES module JS source; caller frees via free(allocator)"
*>
fn String gen_js(ProtoFile* pf, Allocator allocator) => @pool()
{
	DString out;
	out.tinit(8192);
	out.append(JS_RUNTIME);
	out.append_char('\n');

	String pkg_prefix = pf.package.len > 0 ? string::tformat("%s.", pf.package) : "";
	foreach (&svc : pf.services)
	{
		out.appendf("export const %s = Object.freeze({\n", svc.name);
		foreach (&rpc : svc.rpcs)
		{
			out.appendf("\t%s: '/%s%s/%s',\n", rpc.name, pkg_prefix, svc.name, rpc.name);
		}
		out.append("});\n\n");
	}

	foreach (&ed : pf.enums)
	{
		out.appendf("export const %s = Object.freeze({\n", ed.name);
		foreach (&ev : ed.values)
		{
			out.appendf("\t%s: %d,\n", ev.name, ev.number);
		}
		out.append("});\n\n");
	}

	foreach (&m : pf.messages)
	{
		out.appendf("export function encode%s(msg = {}) {\n", m.name);
		out.append("\tconst w = new PbWriter();\n");
		foreach (&f : m.fields)
		{
			emit_js_write_field(&out, pf, f, string::tformat("msg.%s", f.name), false, "\t");
		}
		foreach (&o : m.oneofs)
		{
			foreach (&f : o.fields)
			{
				emit_js_write_field(&out, pf, f, string::tformat("msg.%s", f.name), true, "\t");
			}
		}
		out.append("\treturn w.finish();\n");
		out.append("}\n\n");

		out.appendf("export function decode%s(bytes) {\n", m.name);
		out.append("\tconst r = new PbReader(bytes);\n");
		out.append("\tconst msg = { ");
		bool first_def = true;
		foreach (&f : m.fields)
		{
			if (!first_def) out.append(", ");
			first_def = false;
			out.appendf("%s: %s", f.name, js_default_value(pf, f));
		}
		foreach (&o : m.oneofs)
		{
			if (!first_def) out.append(", ");
			first_def = false;
			out.appendf("%s: null", o.name);
		}
		out.append(" };\n");
		out.append("\twhile (!r.eof()) {\n");
		out.append("\t\tconst tag = r.uint32();\n");
		out.append("\t\tconst field = tag >>> 3;\n");
		out.append("\t\tconst wire = tag & 7;\n");
		out.append("\t\tswitch (field) {\n");
		foreach (&f : m.fields)
		{
			out.appendf("\t\t\tcase %d:\n", f.number);
			emit_js_read_field(&out, pf, f, "\t\t\t\t");
			out.append("\t\t\t\tbreak;\n");
		}
		foreach (&o : m.oneofs)
		{
			foreach (&f : o.fields)
			{
				out.appendf("\t\t\tcase %d:\n", f.number);
				out.appendf("\t\t\t\tmsg.%s = '%s';\n", o.name, f.name);
				emit_js_read_field(&out, pf, f, "\t\t\t\t");
				out.append("\t\t\t\tbreak;\n");
			}
		}
		out.append("\t\t\tdefault:\n");
		out.append("\t\t\t\tr.skip(wire);\n");
		out.append("\t\t\t\tbreak;\n");
		out.append("\t\t}\n");
		out.append("\t}\n");
		out.append("\treturn msg;\n");
		out.append("}\n\n");
	}

	String view = out.str_view();
	if (view.len > 0 && view[^1] == '\n') view = view[:view.len - 1];
	return view.copy(allocator);
}

<* Parsed CLI options for proto_gen. *>
struct CliOptions @local
{
	String proto_path;
	String c3_out;
	String c3_module;
	String js_out;
	String c3_stdout;
	bool no_header;
}

<* Parse CLI arguments supporting both `--flag value` and `--flag=value`. *>
fn CliOptions? parse_cli_args(String[] args) @local
{
	CliOptions opts;
	for (sz i = 1; i < args.len; i++)
	{
		String arg = args[i];
		if (arg == "--c3-out")
		{
			if (i + 1 >= args.len) return INVALID_ARGS~;
			opts.c3_out = args[++i];
		}
		else if (arg.starts_with("--c3-out="))
		{
			opts.c3_out = arg.strip_prefix("--c3-out=");
		}
		else if (arg == "--c3-module")
		{
			if (i + 1 >= args.len) return INVALID_ARGS~;
			opts.c3_module = args[++i];
		}
		else if (arg.starts_with("--c3-module="))
		{
			opts.c3_module = arg.strip_prefix("--c3-module=");
		}
		else if (arg == "--js-out")
		{
			if (i + 1 >= args.len) return INVALID_ARGS~;
			opts.js_out = args[++i];
		}
		else if (arg.starts_with("--js-out="))
		{
			opts.js_out = arg.strip_prefix("--js-out=");
		}
		else if (arg == "--c3-stdout")
		{
			if (i + 1 >= args.len) return INVALID_ARGS~;
			opts.c3_stdout = args[++i];
		}
		else if (arg.starts_with("--c3-stdout="))
		{
			opts.c3_stdout = arg.strip_prefix("--c3-stdout=");
		}
		else if (arg == "--no-header")
		{
			opts.no_header = true;
		}
		else if (arg.starts_with("-"))
		{
			return INVALID_ARGS~;
		}
		else if (opts.proto_path.len == 0)
		{
			opts.proto_path = arg;
		}
		else
		{
			return INVALID_ARGS~;
		}
	}
	if (opts.proto_path.len == 0) return INVALID_ARGS~;
	return opts;
}

<* Ensure parent directory of a file path exists, creating missing directories recursively. *>
fn void? ensure_dir(String dir_path) @local => @pool()
{
	if (dir_path.len == 0 || dir_path == ".") return;
	Path p = path::tnew(dir_path)!;
	(void)path::mkdir(p, recursive: true)!;
}

<*
 Execute the proto_gen CLI with process arguments.

 @param [in] args : "Process argv slice (args[0] is program name)"

 @return "Exit code (0 on success, non-zero on error)"
*>
fn int run_cli(String[] args) => @pool()
{
	CliOptions? parsed_opts = parse_cli_args(args);
	if (catch err = parsed_opts)
	{
		io::eprintn("Usage: proto_gen <schema.proto> [--c3-out <dir>] [--c3-module <mod>] [--js-out <file>] [--c3-stdout=pb|grpc] [--no-header]");
		return 2;
	}
	CliOptions opts = parsed_opts;

	char[]? raw = file::load(mem, opts.proto_path);
	if (catch err = raw)
	{
		io::eprintfn("proto_gen: failed to read %s (%s)", opts.proto_path, err);
		return 1;
	}
	defer alloc::free(mem, raw.ptr);

	ProtoFile? pf_opt = parse_proto((String)raw, mem);
	if (catch err = pf_opt)
	{
		io::eprintfn("proto_gen: failed to parse %s (%s)", opts.proto_path, err);
		return 1;
	}
	ProtoFile pf = pf_opt;
	defer pf.free();

	String stem = file_stem(opts.proto_path);
	String pb_mod = opts.c3_module.len > 0 ? string::tformat("%s::pb", opts.c3_module) : string::tformat("%s_pb", stem);
	String grpc_mod = opts.c3_module.len > 0 ? string::tformat("%s::rpc", opts.c3_module) : string::tformat("%s_grpc", stem);

	if (opts.c3_stdout.len > 0)
	{
		if (opts.c3_stdout == "pb")
		{
			String code = gen_c3_pb(&pf, pb_mod, opts.proto_path, mem, !opts.no_header);
			defer code.free(mem);
			io::print(code);
		}
		else if (opts.c3_stdout == "grpc")
		{
			String code = gen_c3_grpc(&pf, pb_mod, grpc_mod, opts.proto_path, mem, !opts.no_header);
			defer code.free(mem);
			io::print(code);
		}
		else
		{
			io::eprintfn("proto_gen: unknown --c3-stdout value %s (expected pb or grpc)", opts.c3_stdout);
			return 2;
		}
	}

	if (opts.c3_out.len > 0)
	{
		if (catch err = ensure_dir(opts.c3_out))
		{
			io::eprintfn("proto_gen: failed to create %s (%s)", opts.c3_out, err);
			return 1;
		}
		String pb_path = string::tformat("%s/%s_pb.c3", opts.c3_out, stem);
		String pb_code = gen_c3_pb(&pf, pb_mod, opts.proto_path, mem);
		defer pb_code.free(mem);
		if (catch err = file::save(pb_path, (char[])pb_code))
		{
			io::eprintfn("proto_gen: failed to write %s (%s)", pb_path, err);
			return 1;
		}
		io::printfn("wrote %s", pb_path);

		if (pf.services.len() > 0)
		{
			String grpc_path = string::tformat("%s/%s_grpc.c3", opts.c3_out, stem);
			String grpc_code = gen_c3_grpc(&pf, pb_mod, grpc_mod, opts.proto_path, mem);
			defer grpc_code.free(mem);
			if (catch err = file::save(grpc_path, (char[])grpc_code))
			{
				io::eprintfn("proto_gen: failed to write %s (%s)", grpc_path, err);
				return 1;
			}
			io::printfn("wrote %s", grpc_path);
		}
	}

	if (opts.js_out.len > 0)
	{
		if (try dir = opts.js_out.path_tdirname())
		{
			if (catch err = ensure_dir(dir))
			{
				io::eprintfn("proto_gen: failed to create %s (%s)", dir, err);
				return 1;
			}
		}
		String js_code = gen_js(&pf, mem);
		defer js_code.free(mem);
		if (catch err = file::save(opts.js_out, (char[])js_code))
		{
			io::eprintfn("proto_gen: failed to write %s (%s)", opts.js_out, err);
			return 1;
		}
		io::printfn("wrote %s", opts.js_out);
	}

	return 0;
}

fn int main(String[] args) => run_cli(args);

module proto_gen_test @test;
import proto_gen;

fn void parse_and_topo_sort_proto3()
{
	String src = `
		syntax = "proto3";
		package demo.v1;
		// Parent appears before Child to verify topological sorting.
		message Parent {
			Child child = 1;
			sint32 delta = 2;
			fixed64 stamp = 3;
			oneof payload {
				string text = 4;
				Child nested = 5;
			}
		}
		message Child {
			string key = 1;
		}
		enum Mode {
			MODE_NONE = 0;
			MODE_FAST = 0x02;
		}
		service Demo {
			rpc Ping(Parent) returns (Child);
			rpc Stream(stream Parent) returns (stream Child);
		}
	`;

	ProtoFile pf = proto_gen::parse_proto(src, mem)!!;
	defer pf.free();

	test::eq(pf.package, "demo.v1");
	test::eq(pf.enums.len(), 1);
	test::eq(pf.enums[0].values[1].number, 2);
	test::eq(pf.messages.len(), 2);
	test::eq(pf.services.len(), 1);
	test::eq(pf.services[0].rpcs.len(), 2);
	test::eq(pf.services[0].rpcs[1].client_streaming, true);
	test::eq(pf.services[0].rpcs[1].server_streaming, true);

	String pb_code = proto_gen::gen_c3_pb(&pf, "demo::pb", "demo.proto", mem);
	defer pb_code.free(mem);
	sz child_pos = pb_code.index_of("struct Child")!!;
	sz parent_pos = pb_code.index_of("struct Parent")!!;
	test::lt(child_pos, parent_pos);
	test::@check(pb_code.contains("int delta @PbSint(2);"), "sint32 must use @PbSint");
	test::@check(pb_code.contains("ulong stamp @PbFixed(3);"), "fixed64 must use @PbFixed");
	test::@check(pb_code.contains("union payload @PbOneof"), "oneof must use @PbOneof");

	String grpc_code = proto_gen::gen_c3_grpc(&pf, "demo::pb", "demo::rpc", "demo.proto", mem);
	defer grpc_code.free(mem);
	test::@check(grpc_code.contains("const String DEMO_PING = \"/demo.v1.Demo/Ping\";"), "route constant");
	test::@check(grpc_code.contains("grpc::unary_call{Parent, Child}"), "typed unary call");
}

fn void reject_proto2_and_malformed_input()
{
	test::@error(proto_gen::parse_proto("syntax = \"proto2\";", mem), proto_gen::UNSUPPORTED_SYNTAX);
	test::@error(proto_gen::parse_proto("message Broken { string x = 1", mem), proto_gen::UNEXPECTED_EOF);
	test::@error(proto_gen::parse_proto("/* unterminated comment", mem), proto_gen::SYNTAX_ERROR);
}
