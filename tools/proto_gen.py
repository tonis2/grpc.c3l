#!/usr/bin/env python3
"""
Proto3 code generator for grpc.c3l.

Reads a proto3 .proto file and generates:
  - <stem>_pb.c3   : Idiomatic C3 0.8.x structs, constsets, encoders, decoders, and free() helpers
  - <stem>_grpc.c3 : Service method path constants and typed unary/bidi client helpers
  - proto_gen.js   : Zero-dependency ES module codec compatible with both fastjs (no BigInt/TextEncoder) and Node.js
"""

import argparse
import os
import re
import sys
from dataclasses import dataclass, field
from typing import Dict, List, Optional, Tuple


SCALAR_TYPES = {
    "double", "float", "int32", "int64", "uint32", "uint64",
    "sint32", "sint64", "fixed32", "fixed64", "sfixed32", "sfixed64",
    "bool", "string", "bytes",
}

PACKABLE_SCALARS = {
    "double", "float", "int32", "int64", "uint32", "uint64",
    "sint32", "sint64", "fixed32", "fixed64", "sfixed32", "sfixed64",
    "bool",
}


@dataclass
class EnumValue:
    name: str
    number: int


@dataclass
class EnumDef:
    name: str
    values: List[EnumValue] = field(default_factory=list)


@dataclass
class FieldDef:
    name: str
    type_name: str
    number: int
    repeated: bool = False
    oneof_group: Optional[str] = None


@dataclass
class OneofDef:
    name: str
    fields: List[FieldDef] = field(default_factory=list)


@dataclass
class MessageDef:
    name: str
    fields: List[FieldDef] = field(default_factory=list)
    oneofs: List[OneofDef] = field(default_factory=list)


@dataclass
class RpcDef:
    name: str
    req_type: str
    resp_type: str
    client_streaming: bool
    server_streaming: bool


@dataclass
class ServiceDef:
    name: str
    rpcs: List[RpcDef] = field(default_factory=list)


@dataclass
class ProtoFile:
    package: str = ""
    enums: List[EnumDef] = field(default_factory=list)
    messages: List[MessageDef] = field(default_factory=list)
    services: List[ServiceDef] = field(default_factory=list)

    @property
    def enum_map(self) -> Dict[str, EnumDef]:
        return {e.name: e for e in self.enums}

    @property
    def msg_map(self) -> Dict[str, MessageDef]:
        return {m.name: m for m in self.messages}


# ---------------------------------------------------------------------------
# Proto3 Lexer & Parser
# ---------------------------------------------------------------------------

TOKEN_RE = re.compile(
    r"""
    (?P<WS>\s+)
  | (?P<LINECOMMENT>//[^\n]*)
  | (?P<BLOCKCOMMENT>/\*.*?\*/)
  | (?P<STRING>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')
  | (?P<NUMBER>-?(?:0x[0-9a-fA-F]+|\d+))
  | (?P<IDENT>[A-Za-z_][A-Za-z0-9_.]*)
  | (?P<PUNCT>[{};=(),<>[\]])
    """,
    re.VERBOSE | re.DOTALL,
)


def tokenize(src: str) -> List[Tuple[str, str]]:
    tokens: List[Tuple[str, str]] = []
    pos = 0
    while pos < len(src):
        m = TOKEN_RE.match(src, pos)
        if not m:
            snippet = src[pos:pos + 30].replace("\n", "\\n")
            raise SyntaxError(f"Unexpected token at offset {pos}: {snippet!r}")
        pos = m.end()
        kind = m.lastgroup
        if kind in ("WS", "LINECOMMENT", "BLOCKCOMMENT"):
            continue
        assert kind is not None
        tokens.append((kind, m.group()))
    return tokens


class Parser:
    def __init__(self, tokens: List[Tuple[str, str]]):
        self.tokens = tokens
        self.pos = 0

    def eof(self) -> bool:
        return self.pos >= len(self.tokens)

    def peek(self, offset: int = 0) -> Tuple[str, str]:
        if self.pos + offset >= len(self.tokens):
            return ("EOF", "")
        return self.tokens[self.pos + offset]

    def next(self) -> Tuple[str, str]:
        tok = self.peek()
        self.pos += 1
        return tok

    def expect(self, val: str) -> str:
        _, got = self.next()
        if got != val:
            raise SyntaxError(f"Expected {val!r}, got {got!r} at token {self.pos}")
        return got

    def skip_options_brackets(self) -> None:
        if self.peek()[1] == "[":
            depth = 0
            while not self.eof():
                _, v = self.next()
                if v == "[":
                    depth += 1
                elif v == "]":
                    depth -= 1
                    if depth == 0:
                        break

    def skip_statement(self) -> None:
        while not self.eof():
            _, v = self.next()
            if v == ";":
                return
            if v == "{":
                self.skip_braced()
                return

    def skip_braced(self) -> None:
        depth = 1
        while not self.eof() and depth > 0:
            _, v = self.next()
            if v == "{":
                depth += 1
            elif v == "}":
                depth -= 1

    def parse(self) -> ProtoFile:
        pf = ProtoFile()
        while not self.eof():
            _, kw = self.peek()
            if kw == "syntax":
                self.next()
                self.expect("=")
                _, ver = self.next()
                if "proto3" not in ver:
                    raise SyntaxError(f"Only proto3 is supported, got {ver}")
                self.expect(";")
            elif kw == "package":
                self.next()
                _, pkg = self.next()
                pf.package = pkg
                self.expect(";")
            elif kw == "enum":
                pf.enums.append(self.parse_enum())
            elif kw == "message":
                pf.messages.append(self.parse_message())
            elif kw == "service":
                pf.services.append(self.parse_service())
            elif kw in ("option", "import"):
                self.skip_statement()
            elif kw == ";":
                self.next()
            else:
                raise SyntaxError(f"Unexpected top-level token {kw!r}")
        return pf

    def parse_enum(self) -> EnumDef:
        self.expect("enum")
        _, name = self.next()
        self.expect("{")
        ed = EnumDef(name=name)
        while not self.eof() and self.peek()[1] != "}":
            _, tok = self.peek()
            if tok in ("option", "reserved"):
                self.skip_statement()
                continue
            if tok == ";":
                self.next()
                continue
            _, vname = self.next()
            self.expect("=")
            _, vnum = self.next()
            self.skip_options_brackets()
            self.expect(";")
            ed.values.append(EnumValue(name=vname, number=int(vnum, 0)))
        self.expect("}")
        return ed

    def parse_field(self, oneof_group: Optional[str] = None) -> FieldDef:
        repeated = False
        if self.peek()[1] == "repeated":
            self.next()
            repeated = True
        elif self.peek()[1] == "optional":
            self.next()
        _, ftype = self.next()
        _, fname = self.next()
        self.expect("=")
        _, fnum = self.next()
        self.skip_options_brackets()
        self.expect(";")
        return FieldDef(
            name=fname,
            type_name=ftype,
            number=int(fnum, 0),
            repeated=repeated,
            oneof_group=oneof_group,
        )

    def parse_message(self) -> MessageDef:
        self.expect("message")
        _, name = self.next()
        self.expect("{")
        md = MessageDef(name=name)
        while not self.eof() and self.peek()[1] != "}":
            _, tok = self.peek()
            if tok in ("option", "reserved"):
                self.skip_statement()
            elif tok == ";":
                self.next()
            elif tok == "oneof":
                self.next()
                _, oname = self.next()
                self.expect("{")
                od = OneofDef(name=oname)
                while not self.eof() and self.peek()[1] != "}":
                    if self.peek()[1] == "option":
                        self.skip_statement()
                        continue
                    od.fields.append(self.parse_field(oneof_group=oname))
                self.expect("}")
                md.oneofs.append(od)
            else:
                md.fields.append(self.parse_field())
        self.expect("}")
        return md

    def parse_service(self) -> ServiceDef:
        self.expect("service")
        _, name = self.next()
        self.expect("{")
        sd = ServiceDef(name=name)
        while not self.eof() and self.peek()[1] != "}":
            _, tok = self.peek()
            if tok == "option":
                self.skip_statement()
                continue
            if tok == ";":
                self.next()
                continue
            self.expect("rpc")
            _, rname = self.next()
            self.expect("(")
            cstream = False
            if self.peek()[1] == "stream":
                self.next()
                cstream = True
            _, req_type = self.next()
            self.expect(")")
            self.expect("returns")
            self.expect("(")
            sstream = False
            if self.peek()[1] == "stream":
                self.next()
                sstream = True
            _, resp_type = self.next()
            self.expect(")")
            if self.peek()[1] == "{":
                self.next()
                self.skip_braced()
            else:
                self.expect(";")
            sd.rpcs.append(RpcDef(
                name=rname,
                req_type=req_type,
                resp_type=resp_type,
                client_streaming=cstream,
                server_streaming=sstream,
            ))
        self.expect("}")
        return sd


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def to_snake(name: str) -> str:
    s1 = re.sub(r"(.)([A-Z][a-z]+)", r"\1_\2", name)
    return re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", s1).lower()


def to_pascal(name: str) -> str:
    return "".join(part[:1].upper() + part[1:] for part in name.split("_") if part)


def to_upper_snake(name: str) -> str:
    return to_snake(name).upper()


C3_SCALAR_MAP = {
    "double": "double",
    "float": "float",
    "int32": "int",
    "int64": "long",
    "uint32": "uint",
    "uint64": "ulong",
    "sint32": "int",
    "sint64": "long",
    "fixed32": "uint",
    "fixed64": "ulong",
    "sfixed32": "int",
    "sfixed64": "long",
    "bool": "bool",
    "string": "String",
    "bytes": "char[]",
}

C3_WRITE_FN = {
    "double": "write_double",
    "float": "write_float",
    "int32": "write_int32",
    "int64": "write_int64",
    "uint32": "write_uint32",
    "uint64": "write_uint64",
    "sint32": "write_sint32",
    "sint64": "write_sint64",
    "fixed32": "write_fixed32",
    "fixed64": "write_fixed64",
    "sfixed32": "write_sfixed32",
    "sfixed64": "write_sfixed64",
    "bool": "write_bool",
    "string": "write_string",
    "bytes": "write_bytes",
}

C3_READ_FN = {
    "double": "read_double",
    "float": "read_float",
    "int32": "read_int32",
    "int64": "read_int64",
    "uint32": "read_uint32",
    "uint64": "read_uint64",
    "sint32": "read_sint32",
    "sint64": "read_sint64",
    "fixed32": "read_fixed32",
    "fixed64": "read_fixed64",
    "sfixed32": "read_sfixed32",
    "sfixed64": "read_sfixed64",
    "bool": "read_bool",
}


def c3_type(pf: ProtoFile, ftype: str) -> str:
    if ftype in C3_SCALAR_MAP:
        return C3_SCALAR_MAP[ftype]
    return ftype


def msg_has_allocations(pf: ProtoFile, msg: MessageDef, seen: Optional[set] = None) -> bool:
    seen = seen or set()
    if msg.name in seen:
        return False
    seen.add(msg.name)
    all_fields = list(msg.fields)
    for o in msg.oneofs:
        all_fields.extend(o.fields)
    for f in all_fields:
        if f.repeated or f.type_name in ("string", "bytes"):
            return True
        if f.type_name in pf.msg_map and msg_has_allocations(pf, pf.msg_map[f.type_name], seen):
            return True
    return False


def topo_sort_messages(pf: ProtoFile) -> List[MessageDef]:
    """Order messages so embedded submessages are declared before parents."""
    ordered: List[MessageDef] = []
    visited: set = set()
    msg_map = pf.msg_map

    def visit(m: MessageDef) -> None:
        if m.name in visited:
            return
        visited.add(m.name)
        all_fields = list(m.fields)
        for o in m.oneofs:
            all_fields.extend(o.fields)
        for f in all_fields:
            if not f.repeated and f.type_name in msg_map:
                visit(msg_map[f.type_name])
        ordered.append(m)

    for m in pf.messages:
        visit(m)
    return ordered


# ---------------------------------------------------------------------------
# C3 Protobuf Generator (<stem>_pb.c3)
# ---------------------------------------------------------------------------

def gen_c3_pb(pf: ProtoFile, module_name: str, proto_path: str) -> str:
    out: List[str] = []
    enums = pf.enum_map
    msgs = pf.msg_map
    sorted_msgs = topo_sort_messages(pf)

    out.append("<*")
    out.append(f" Generated Protobuf v3 types and codecs from {os.path.basename(proto_path)}.")
    out.append(" Do not edit by hand; regenerate with tools/proto_gen.py.")
    out.append("*>")
    out.append(f"module {module_name};")
    out.append("import grpc::pb, std::collections::list;")
    out.append("")

    # Enums as constset : inline int (proto3 open wire enums).
    for ed in pf.enums:
        out.append(f"<* Protobuf enum {ed.name}. *>")
        out.append(f"constset {ed.name} : inline int")
        out.append("{")
        for ev in ed.values:
            out.append(f"\t{ev.name} = {ev.number},")
        out.append("}")
        out.append("")

    # Oneof tag enums + Message structs.
    for m in sorted_msgs:
        for o in m.oneofs:
            case_enum = f"{m.name}{to_pascal(o.name)}Case"
            out.append(f"<* Active branch discriminant for {m.name}.{o.name}. *>")
            out.append(f"enum {case_enum} : char")
            out.append("{")
            out.append("\tNONE,")
            for f in o.fields:
                out.append(f"\t{f.name.upper()},")
            out.append("}")
            out.append("")

        out.append(f"<* Protobuf message {m.name}. *>")
        out.append(f"struct {m.name}")
        out.append("{")
        for f in m.fields:
            ct = c3_type(pf, f.type_name)
            if f.repeated:
                out.append(f"\t{ct}[] {f.name};")
            elif f.type_name in msgs:
                out.append(f"\tbool has_{f.name};")
                out.append(f"\t{ct} {f.name};")
            else:
                out.append(f"\t{ct} {f.name};")
        for o in m.oneofs:
            case_enum = f"{m.name}{to_pascal(o.name)}Case"
            out.append(f"\t{case_enum} {o.name}_case;")
            out.append(f"\tunion {o.name}")
            out.append("\t{")
            for f in o.fields:
                ct = c3_type(pf, f.type_name)
                out.append(f"\t\t{ct} {f.name};")
            out.append("\t}")
        out.append("}")
        out.append("")

    # Methods: free, encode, marshal, decode_<snake>.
    for m in sorted_msgs:
        alloc_used = msg_has_allocations(pf, m)

        # free()
        out.append("<*")
        out.append(f" Release all strings, byte slices, and repeated slices owned by {m.name}.")
        out.append("")
        out.append(' @param [&inout] allocator : "Allocator passed to decode()"')
        out.append("*>")
        alloc_param = "Allocator allocator" if alloc_used else "Allocator allocator @unused"
        out.append(f"fn void {m.name}.free(&self, {alloc_param})")
        out.append("{")
        for f in m.fields:
            if f.repeated:
                if f.type_name == "string":
                    out.append(f"\tforeach (s : self.{f.name}) if (s.len > 0) s.free(allocator);")
                elif f.type_name == "bytes":
                    out.append(f"\tforeach (b : self.{f.name}) if (b.len > 0) alloc::free(allocator, b.ptr);")
                elif f.type_name in msgs and msg_has_allocations(pf, msgs[f.type_name]):
                    out.append(f"\tforeach (&it : self.{f.name}) it.free(allocator);")
                out.append(f"\tif (self.{f.name}.len > 0) alloc::free(allocator, self.{f.name}.ptr);")
                out.append(f"\tself.{f.name} = {{}};")
            elif f.type_name == "string":
                out.append(f"\tif (self.{f.name}.len > 0) self.{f.name}.free(allocator);")
                out.append(f"\tself.{f.name} = \"\";")
            elif f.type_name == "bytes":
                out.append(f"\tif (self.{f.name}.len > 0) alloc::free(allocator, self.{f.name}.ptr);")
                out.append(f"\tself.{f.name} = {{}};")
            elif f.type_name in msgs and msg_has_allocations(pf, msgs[f.type_name]):
                out.append(f"\tif (self.has_{f.name}) self.{f.name}.free(allocator);")
                out.append(f"\tself.has_{f.name} = false;")
        for o in m.oneofs:
            emit_c3_oneof_free(out, pf, o, "self", "\t")
        out.append("}")
        out.append("")

        # encode()
        out.append("<*")
        out.append(f" Encode {m.name} into enc in Protobuf v3 binary format.")
        out.append("")
        out.append(' @param [&inout] enc : "Destination PbEncoder"')
        out.append("*>")
        out.append(f"fn void {m.name}.encode(&self, PbEncoder* enc)")
        out.append("{")
        for f in m.fields:
            if f.repeated:
                emit_c3_repeated_encode(out, pf, f, "\t")
            elif f.type_name in msgs:
                out.append(f"\tif (self.has_{f.name})")
                out.append("\t{")
                out.append("\t\tPbEncoder sub;")
                out.append("\t\tsub.init(enc.buf.allocator, 64);")
                out.append("\t\tdefer sub.free();")
                out.append(f"\t\tself.{f.name}.encode(&sub);")
                out.append(f"\t\tenc.write_message({f.number}, sub.bytes());")
                out.append("\t}")
            elif f.type_name in enums:
                out.append(f"\tenc.write_enum({f.number}, (int)self.{f.name});")
            else:
                out.append(f"\tenc.{C3_WRITE_FN[f.type_name]}({f.number}, self.{f.name});")

        for o in m.oneofs:
            out.append(f"\tswitch (self.{o.name}_case)")
            out.append("\t{")
            out.append("\t\tcase NONE: break;")
            for f in o.fields:
                out.append(f"\t\tcase {f.name.upper()}:")
                if f.type_name in msgs:
                    out.append("\t\t\tPbEncoder sub;")
                    out.append("\t\t\tsub.init(enc.buf.allocator, 64);")
                    out.append("\t\t\tdefer sub.free();")
                    out.append(f"\t\t\tself.{o.name}.{f.name}.encode(&sub);")
                    out.append(f"\t\t\tenc.write_message({f.number}, sub.bytes());")
                elif f.type_name in enums:
                    out.append(f"\t\t\tenc.write_enum({f.number}, (int)self.{o.name}.{f.name}, emit_default: true);")
                else:
                    out.append(f"\t\t\tenc.{C3_WRITE_FN[f.type_name]}({f.number}, self.{o.name}.{f.name}, emit_default: true);")
            out.append("\t}")
        out.append("}")
        out.append("")

        # marshal()
        out.append("<*")
        out.append(f" Serialize {m.name} into a freshly allocated byte slice.")
        out.append("")
        out.append(' @param [&inout] allocator : "Owns the returned byte slice"')
        out.append("")
        out.append(' @return "Encoded Protobuf wire bytes; caller frees via alloc::free(allocator, bytes.ptr)"')
        out.append("*>")
        out.append(f"fn char[] {m.name}.marshal(&self, Allocator allocator)")
        out.append("{")
        out.append("\tPbEncoder enc;")
        out.append("\tenc.init(allocator, 64);")
        out.append("\tdefer enc.free();")
        out.append("\tself.encode(&enc);")
        out.append("\tchar[] view = enc.bytes();")
        out.append("\tif (view.len == 0) return {};")
        out.append("\tchar[] copy = alloc::new_array(allocator, char, view.len);")
        out.append("\tmem::copy(copy.ptr, view.ptr, view.len);")
        out.append("\treturn copy;")
        out.append("}")
        out.append("")

        # decode_<snake>()
        fn_dec = f"decode_{to_snake(m.name)}"
        out.append("<*")
        out.append(f" Decode {m.name} from Protobuf v3 wire bytes.")
        out.append("")
        out.append(' @param [in] data : "Wire bytes to parse"')
        out.append(' @param [&inout] allocator : "Owns decoded strings, byte slices, and repeated slices"')
        out.append("")
        out.append(f' @return "Decoded {m.name}; caller calls free(allocator)"')
        out.append(" @return? pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED")
        out.append("*>")
        dec_alloc = "Allocator allocator" if alloc_used else "Allocator allocator @unused"
        out.append(f"fn {m.name}? {fn_dec}(char[] data, {dec_alloc})")
        out.append("{")
        out.append(f"\t{m.name} msg;")
        if alloc_used:
            out.append("\tdefer catch msg.free(allocator);")

        # Declare temporary List accumulators for repeated fields.
        rep_fields = [f for f in m.fields if f.repeated]
        for f in rep_fields:
            ct = c3_type(pf, f.type_name)
            out.append(f"\tList {{{ct}}} list_{f.name};")
            out.append(f"\tlist_{f.name}.init(allocator);")
            out.append(f"\tdefer list_{f.name}.free();")

        out.append("\tPbDecoder dec = pb::decoder_init(data);")
        out.append("\twhile (!dec.eof())")
        out.append("\t{")
        out.append("\t\tPbTag tag = dec.next_tag()!;")
        out.append("\t\tswitch (tag.field_number)")
        out.append("\t\t{")

        for f in m.fields:
            out.append(f"\t\t\tcase {f.number}:")
            emit_c3_field_decode(out, pf, f, "msg", f"list_{f.name}", "\t\t\t\t")

        for o in m.oneofs:
            for f in o.fields:
                out.append(f"\t\t\tcase {f.number}:")
                emit_c3_oneof_decode(out, pf, o, f, "\t\t\t\t")

        out.append("\t\t\tdefault:")
        out.append("\t\t\t\tdec.skip_field(tag.wire_type)!;")
        out.append("\t\t}")
        out.append("\t}")

        for f in rep_fields:
            out.append(f"\tif (list_{f.name}.len() > 0) msg.{f.name} = list_{f.name}.to_array(allocator);")

        out.append("\treturn msg;")
        out.append("}")
        out.append("")

    return "\n".join(out)


def emit_c3_repeated_encode(out: List[str], pf: ProtoFile, f: FieldDef, ind: str) -> None:
    if f.type_name == "float":
        out.append(f"{ind}enc.write_packed_float({f.number}, self.{f.name});")
    elif f.type_name == "double":
        out.append(f"{ind}enc.write_packed_double({f.number}, self.{f.name});")
    elif f.type_name == "uint64":
        out.append(f"{ind}enc.write_packed_uint64({f.number}, self.{f.name});")
    elif f.type_name == "uint32":
        out.append(f"{ind}enc.write_packed_uint32({f.number}, self.{f.name});")
    elif f.type_name == "int32":
        out.append(f"{ind}enc.write_packed_int32({f.number}, self.{f.name});")
    elif f.type_name in pf.msg_map:
        out.append(f"{ind}foreach (&it : self.{f.name})")
        out.append(f"{ind}{{")
        out.append(f"{ind}\tPbEncoder sub;")
        out.append(f"{ind}\tsub.init(enc.buf.allocator, 64);")
        out.append(f"{ind}\tdefer sub.free();")
        out.append(f"{ind}\tit.encode(&sub);")
        out.append(f"{ind}\tenc.write_message({f.number}, sub.bytes());")
        out.append(f"{ind}}}")
    elif f.type_name in pf.enum_map:
        out.append(f"{ind}foreach (v : self.{f.name}) enc.write_enum({f.number}, (int)v, emit_default: true);")
    elif f.type_name in ("string", "bytes"):
        out.append(f"{ind}foreach (v : self.{f.name}) enc.{C3_WRITE_FN[f.type_name]}({f.number}, v, emit_default: true);")
    else:
        out.append(f"{ind}foreach (v : self.{f.name}) enc.{C3_WRITE_FN[f.type_name]}({f.number}, v, emit_default: true);")


def emit_c3_field_decode(out: List[str], pf: ProtoFile, f: FieldDef, target: str, list_var: str, ind: str) -> None:
    ft = f.type_name
    if f.repeated:
        if ft in pf.msg_map:
            out.append(f"{ind}if (tag.wire_type != LEN) {{ dec.skip_field(tag.wire_type)!; continue; }}")
            out.append(f"{ind}char[] sub = dec.read_bytes()!;")
            out.append(f"{ind}{list_var}.push(decode_{to_snake(ft)}(sub, allocator)!);")
        elif ft == "string":
            out.append(f"{ind}if (tag.wire_type != LEN) {{ dec.skip_field(tag.wire_type)!; continue; }}")
            out.append(f"{ind}{list_var}.push(dec.read_string()!.copy(allocator));")
        elif ft == "bytes":
            out.append(f"{ind}if (tag.wire_type != LEN) {{ dec.skip_field(tag.wire_type)!; continue; }}")
            out.append(f"{ind}char[] raw = dec.read_bytes()!;")
            out.append(f"{ind}char[] cp = raw.len > 0 ? alloc::new_array(allocator, char, raw.len) : {{}};")
            out.append(f"{ind}if (raw.len > 0) mem::copy(cp.ptr, raw.ptr, raw.len);")
            out.append(f"{ind}{list_var}.push(cp);")
        elif ft in pf.enum_map:
            out.append(f"{ind}if (tag.wire_type == LEN)")
            out.append(f"{ind}{{")
            out.append(f"{ind}\tPbDecoder sub = dec.read_subdecoder()!;")
            out.append(f"{ind}\twhile (!sub.eof()) {list_var}.push(({ft})sub.read_enum()!);")
            out.append(f"{ind}}}")
            out.append(f"{ind}else")
            out.append(f"{ind}{{")
            out.append(f"{ind}\t{list_var}.push(({ft})dec.read_enum()!);")
            out.append(f"{ind}}}")
        else:
            rfn = C3_READ_FN[ft]
            out.append(f"{ind}if (tag.wire_type == LEN)")
            out.append(f"{ind}{{")
            out.append(f"{ind}\tPbDecoder sub = dec.read_subdecoder()!;")
            out.append(f"{ind}\twhile (!sub.eof()) {list_var}.push(sub.{rfn}()!);")
            out.append(f"{ind}}}")
            out.append(f"{ind}else")
            out.append(f"{ind}{{")
            out.append(f"{ind}\t{list_var}.push(dec.{rfn}()!);")
            out.append(f"{ind}}}")
        return

    # Non-repeated field.
    if ft in pf.msg_map:
        out.append(f"{ind}if (tag.wire_type != LEN) {{ dec.skip_field(tag.wire_type)!; continue; }}")
        out.append(f"{ind}char[] sub = dec.read_bytes()!;")
        if msg_has_allocations(pf, pf.msg_map[ft]):
            out.append(f"{ind}if ({target}.has_{f.name}) {target}.{f.name}.free(allocator);")
        out.append(f"{ind}{target}.{f.name} = decode_{to_snake(ft)}(sub, allocator)!;")
        out.append(f"{ind}{target}.has_{f.name} = true;")
    elif ft == "string":
        out.append(f"{ind}if (tag.wire_type != LEN) {{ dec.skip_field(tag.wire_type)!; continue; }}")
        out.append(f"{ind}if ({target}.{f.name}.len > 0) {target}.{f.name}.free(allocator);")
        out.append(f"{ind}{target}.{f.name} = dec.read_string()!.copy(allocator);")
    elif ft == "bytes":
        out.append(f"{ind}if (tag.wire_type != LEN) {{ dec.skip_field(tag.wire_type)!; continue; }}")
        out.append(f"{ind}if ({target}.{f.name}.len > 0) alloc::free(allocator, {target}.{f.name}.ptr);")
        out.append(f"{ind}char[] raw = dec.read_bytes()!;")
        out.append(f"{ind}{target}.{f.name} = raw.len > 0 ? alloc::new_array(allocator, char, raw.len) : {{}};")
        out.append(f"{ind}if (raw.len > 0) mem::copy({target}.{f.name}.ptr, raw.ptr, raw.len);")
    elif ft in pf.enum_map:
        out.append(f"{ind}{target}.{f.name} = ({ft})dec.read_enum()!;")
    else:
        out.append(f"{ind}{target}.{f.name} = dec.{C3_READ_FN[ft]}()!;")


def emit_c3_oneof_free(out: List[str], pf: ProtoFile, o: OneofDef, target: str, ind: str) -> None:
    msgs = pf.msg_map
    o_has_alloc = any(
        f.type_name in ("string", "bytes") or
        (f.type_name in msgs and msg_has_allocations(pf, msgs[f.type_name]))
        for f in o.fields
    )
    if not o_has_alloc:
        return
    out.append(f"{ind}switch ({target}.{o.name}_case)")
    out.append(f"{ind}{{")
    out.append(f"{ind}\tcase NONE: break;")
    for f in o.fields:
        if f.type_name == "string":
            out.append(f"{ind}\tcase {f.name.upper()}: if ({target}.{o.name}.{f.name}.len > 0) {target}.{o.name}.{f.name}.free(allocator);")
        elif f.type_name == "bytes":
            out.append(f"{ind}\tcase {f.name.upper()}: if ({target}.{o.name}.{f.name}.len > 0) alloc::free(allocator, {target}.{o.name}.{f.name}.ptr);")
        elif f.type_name in msgs and msg_has_allocations(pf, msgs[f.type_name]):
            out.append(f"{ind}\tcase {f.name.upper()}: {target}.{o.name}.{f.name}.free(allocator);")
        else:
            out.append(f"{ind}\tcase {f.name.upper()}: break;")
    out.append(f"{ind}}}")
    out.append(f"{ind}{target}.{o.name}_case = NONE;")


def emit_c3_oneof_decode(out: List[str], pf: ProtoFile, o: OneofDef, f: FieldDef, ind: str) -> None:
    ft = f.type_name
    emit_c3_oneof_free(out, pf, o, "msg", ind)
    if ft in pf.msg_map:
        out.append(f"{ind}if (tag.wire_type != LEN) {{ dec.skip_field(tag.wire_type)!; continue; }}")
        out.append(f"{ind}char[] sub = dec.read_bytes()!;")
        out.append(f"{ind}msg.{o.name}.{f.name} = decode_{to_snake(ft)}(sub, allocator)!;")
    elif ft == "string":
        out.append(f"{ind}if (tag.wire_type != LEN) {{ dec.skip_field(tag.wire_type)!; continue; }}")
        out.append(f"{ind}msg.{o.name}.{f.name} = dec.read_string()!.copy(allocator);")
    elif ft == "bytes":
        out.append(f"{ind}if (tag.wire_type != LEN) {{ dec.skip_field(tag.wire_type)!; continue; }}")
        out.append(f"{ind}char[] raw = dec.read_bytes()!;")
        out.append(f"{ind}msg.{o.name}.{f.name} = raw.len > 0 ? alloc::new_array(allocator, char, raw.len) : {{}};")
        out.append(f"{ind}if (raw.len > 0) mem::copy(msg.{o.name}.{f.name}.ptr, raw.ptr, raw.len);")
    elif ft in pf.enum_map:
        out.append(f"{ind}msg.{o.name}.{f.name} = ({ft})dec.read_enum()!;")
    else:
        out.append(f"{ind}msg.{o.name}.{f.name} = dec.{C3_READ_FN[ft]}()!;")
    out.append(f"{ind}msg.{o.name}_case = {f.name.upper()};")


# ---------------------------------------------------------------------------
# C3 gRPC Stubs Generator (<stem>_grpc.c3)
# ---------------------------------------------------------------------------

def gen_c3_grpc(pf: ProtoFile, pb_module: str, grpc_module: str, proto_path: str) -> str:
    out: List[str] = []
    out.append("<*")
    out.append(f" Generated gRPC service route constants and client helpers from {os.path.basename(proto_path)}.")
    out.append(" Do not edit by hand; regenerate with tools/proto_gen.py.")
    out.append("*>")
    out.append(f"module {grpc_module};")
    out.append(f"import grpc, grpc::h2, grpc::pb, {pb_module};")
    out.append("")
    out.append("<* Returned by typed unary client helpers when the server responds with a non-OK gRPC status. *>")
    out.append("excuse RPC_STATUS_ERROR;")
    out.append("")

    pkg_prefix = f"{pf.package}." if pf.package else ""
    for svc in pf.services:
        for rpc in svc.rpcs:
            cname = f"{to_upper_snake(svc.name)}_{to_upper_snake(rpc.name)}"
            path = f"/{pkg_prefix}{svc.name}/{rpc.name}"
            out.append(f"<* Full gRPC method path for {svc.name}.{rpc.name}. *>")
            out.append(f'const String {cname} = "{path}";')
        out.append("")

    for svc in pf.services:
        for rpc in svc.rpcs:
            cname = f"{to_upper_snake(svc.name)}_{to_upper_snake(rpc.name)}"
            fn_name = f"{to_snake(svc.name)}_{to_snake(rpc.name)}"
            if not rpc.client_streaming and not rpc.server_streaming:
                out.append("<*")
                out.append(f" Call unary RPC {svc.name}.{rpc.name}.")
                out.append("")
                out.append(' @param [&inout] client : "Connected GrpcClient"')
                out.append(' @param [&in] req : "Request message to encode"')
                out.append(' @param [&inout] allocator : "Owns decoded response allocations"')
                out.append(' @param timeout_ms : "RPC deadline in milliseconds"')
                out.append("")
                out.append(f' @return "Decoded {rpc.resp_type}; caller calls free(allocator)"')
                out.append(" @return? RPC_STATUS_ERROR, grpc::CONNECTION_CLOSED, grpc::TIMEOUT, grpc::COMPRESSION_UNSUPPORTED, grpc::MESSAGE_TOO_LARGE, pb::TRUNCATED, pb::INVALID_VARINT, pb::INVALID_TAG, pb::INVALID_WIRE_TYPE, pb::DEPTH_LIMIT_EXCEEDED")
                out.append("*>")
                out.append(f"fn {rpc.resp_type}? {fn_name}(GrpcClient* client, {rpc.req_type}* req, Allocator allocator, long timeout_ms = 5000)")
                out.append("{")
                out.append("\tchar[] req_bytes = req.marshal(allocator);")
                out.append("\tdefer if (req_bytes.len > 0) alloc::free(allocator, req_bytes.ptr);")
                out.append(f"\tUnaryResponse resp = client.unary({cname}, req_bytes, allocator, timeout_ms)!;")
                out.append("\tdefer resp.free(allocator);")
                out.append("\tif (resp.status != StatusCode.OK) return RPC_STATUS_ERROR~;")
                out.append(f"\treturn {pb_module}::decode_{to_snake(rpc.resp_type)}(resp.payload, allocator);")
                out.append("}")
                out.append("")
            elif rpc.client_streaming and rpc.server_streaming:
                out.append("<*")
                out.append(f" Open bidirectional stream {svc.name}.{rpc.name}.")
                out.append("")
                out.append(' @param [&inout] client : "Connected GrpcClient"')
                out.append("")
                out.append(' @return "HTTP/2 StreamId for send_message/recv_message"')
                out.append(" @return? grpc::CONNECTION_CLOSED")
                out.append("*>")
                out.append(f"fn StreamId? open_{fn_name}(GrpcClient* client)")
                out.append("{")
                out.append(f"\treturn client.open_bidi({cname});")
                out.append("}")
                out.append("")

    return "\n".join(out)


# ---------------------------------------------------------------------------
# JS Protobuf Generator (proto_gen.js — zero BigInt, zero TextEncoder)
# ---------------------------------------------------------------------------

JS_RUNTIME = """\
// Generated Protobuf v3 codec & gRPC paths (zero-dependency, fastjs + Node.js compatible).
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
"""

JS_WIRE_TYPE = {
    "double": 1, "float": 5, "int32": 0, "int64": 0, "uint32": 0, "uint64": 0,
    "sint32": 0, "sint64": 0, "fixed32": 5, "fixed64": 1, "sfixed32": 5, "sfixed64": 1,
    "bool": 0, "string": 2, "bytes": 2,
}

JS_WRITE_METHOD = {
    "double": "float64", "float": "float32", "int32": "varint64", "int64": "varint64",
    "uint32": "varint32", "uint64": "varint64", "sint32": "zigzag32", "sint64": "zigzag64",
    "fixed32": "fixed32", "fixed64": "fixed64", "sfixed32": "sfixed32", "sfixed64": "fixed64",
    "bool": "varint32", "string": "string", "bytes": "bytes",
}

JS_READ_METHOD = {
    "double": "float64", "float": "float32", "int32": "int32", "int64": "int64",
    "uint32": "uint32", "uint64": "uint64", "sint32": "sint32", "sint64": "sint64",
    "fixed32": "fixed32", "fixed64": "fixed64", "sfixed32": "sfixed32", "sfixed64": "sfixed64",
    "bool": "bool", "string": "string", "bytes": "bytes",
}


def js_default_value(pf: ProtoFile, f: FieldDef) -> str:
    if f.repeated:
        return "[]"
    if f.type_name in pf.msg_map:
        return "null"
    if f.type_name == "string":
        return "''"
    if f.type_name == "bytes":
        return "new Uint8Array(0)"
    if f.type_name == "bool":
        return "false"
    return "0"


def emit_js_write_field(out: List[str], pf: ProtoFile, f: FieldDef, expr: str, emit_default: bool, ind: str) -> None:
    ft = f.type_name
    if f.repeated:
        out.append(f"{ind}if ({expr} && {expr}.length > 0) {{")
        if ft in pf.msg_map:
            out.append(f"{ind}\tfor (let i = 0; i < {expr}.length; i++) {{")
            out.append(f"{ind}\t\tconst sub = encode{ft}({expr}[i]);")
            out.append(f"{ind}\t\tw.tag({f.number}, 2); w.bytes(sub);")
            out.append(f"{ind}\t}}")
        elif ft in PACKABLE_SCALARS or ft in pf.enum_map:
            wmeth = "varint64" if ft in pf.enum_map else JS_WRITE_METHOD[ft]
            out.append(f"{ind}\tconst pw = new PbWriter({expr}.length * 4);")
            out.append(f"{ind}\tfor (let i = 0; i < {expr}.length; i++) pw.{wmeth}({expr}[i] ? ({'1' if ft == 'bool' else f'{expr}[i]'}) : 0);")
            out.append(f"{ind}\tw.tag({f.number}, 2); w.bytes(pw.finish());")
        else:
            wmeth = JS_WRITE_METHOD[ft]
            out.append(f"{ind}\tfor (let i = 0; i < {expr}.length; i++) {{ w.tag({f.number}, 2); w.{wmeth}({expr}[i]); }}")
        out.append(f"{ind}}}")
        return

    if ft in pf.msg_map:
        out.append(f"{ind}if ({expr} != null) {{ const sub = encode{ft}({expr}); w.tag({f.number}, 2); w.bytes(sub); }}")
    elif ft in pf.enum_map:
        cond = f"{expr} !== undefined && {expr} !== null" if emit_default else f"{expr}"
        out.append(f"{ind}if ({cond}) {{ w.tag({f.number}, 0); w.varint64({expr} | 0); }}")
    elif ft == "bool":
        cond = f"{expr} !== undefined && {expr} !== null" if emit_default else f"{expr}"
        out.append(f"{ind}if ({cond}) {{ w.tag({f.number}, 0); w.varint32({expr} ? 1 : 0); }}")
    elif ft == "string":
        cond = f"{expr} !== undefined && {expr} !== null" if emit_default else f"{expr} && {expr}.length > 0"
        out.append(f"{ind}if ({cond}) {{ w.tag({f.number}, 2); w.string({expr}); }}")
    elif ft == "bytes":
        cond = f"{expr} !== undefined && {expr} !== null" if emit_default else f"{expr} && {expr}.length > 0"
        out.append(f"{ind}if ({cond}) {{ w.tag({f.number}, 2); w.bytes({expr}); }}")
    else:
        wire = JS_WIRE_TYPE[ft]
        wmeth = JS_WRITE_METHOD[ft]
        cond = f"{expr} !== undefined && {expr} !== null" if emit_default else f"{expr}"
        out.append(f"{ind}if ({cond}) {{ w.tag({f.number}, {wire}); w.{wmeth}({expr}); }}")


def emit_js_read_field(out: List[str], pf: ProtoFile, f: FieldDef, ind: str) -> None:
    ft = f.type_name
    if f.repeated:
        if ft in pf.msg_map:
            out.append(f"{ind}msg.{f.name}.push(decode{ft}(r.bytes()));")
        elif ft in PACKABLE_SCALARS or ft in pf.enum_map:
            rmeth = "int32" if ft in pf.enum_map else JS_READ_METHOD[ft]
            out.append(f"{ind}if (wire === 2) {{ const sr = r.subreader(); while (!sr.eof()) msg.{f.name}.push(sr.{rmeth}()); }}")
            out.append(f"{ind}else {{ msg.{f.name}.push(r.{rmeth}()); }}")
        else:
            out.append(f"{ind}msg.{f.name}.push(r.{JS_READ_METHOD[ft]}());")
    elif ft in pf.msg_map:
        out.append(f"{ind}msg.{f.name} = decode{ft}(r.bytes());")
    elif ft in pf.enum_map:
        out.append(f"{ind}msg.{f.name} = r.int32();")
    else:
        out.append(f"{ind}msg.{f.name} = r.{JS_READ_METHOD[ft]}();")


def gen_js(pf: ProtoFile) -> str:
    out: List[str] = [JS_RUNTIME]

    pkg_prefix = f"{pf.package}." if pf.package else ""
    for svc in pf.services:
        out.append(f"export const {svc.name} = Object.freeze({{")
        for rpc in svc.rpcs:
            out.append(f"\t{rpc.name}: '/{pkg_prefix}{svc.name}/{rpc.name}',")
        out.append("});")
        out.append("")

    for ed in pf.enums:
        out.append(f"export const {ed.name} = Object.freeze({{")
        for ev in ed.values:
            out.append(f"\t{ev.name}: {ev.number},")
        out.append("});")
        out.append("")

    for m in pf.messages:
        out.append(f"export function encode{m.name}(msg = {{}}) {{")
        out.append("\tconst w = new PbWriter();")
        for f in m.fields:
            emit_js_write_field(out, pf, f, f"msg.{f.name}", emit_default=False, ind="\t")
        for o in m.oneofs:
            for f in o.fields:
                emit_js_write_field(out, pf, f, f"msg.{f.name}", emit_default=True, ind="\t")
        out.append("\treturn w.finish();")
        out.append("}")
        out.append("")

        out.append(f"export function decode{m.name}(bytes) {{")
        out.append("\tconst r = new PbReader(bytes);")
        defaults = [f"{f.name}: {js_default_value(pf, f)}" for f in m.fields]
        for o in m.oneofs:
            defaults.append(f"{o.name}: null")
        out.append("\tconst msg = { " + ", ".join(defaults) + " };")
        out.append("\twhile (!r.eof()) {")
        out.append("\t\tconst tag = r.uint32();")
        out.append("\t\tconst field = tag >>> 3;")
        out.append("\t\tconst wire = tag & 7;")
        out.append("\t\tswitch (field) {")
        for f in m.fields:
            out.append(f"\t\t\tcase {f.number}:")
            emit_js_read_field(out, pf, f, "\t\t\t\t")
            out.append("\t\t\t\tbreak;")
        for o in m.oneofs:
            for f in o.fields:
                out.append(f"\t\t\tcase {f.number}:")
                out.append(f"\t\t\t\tmsg.{o.name} = '{f.name}';")
                emit_js_read_field(out, pf, f, "\t\t\t\t")
                out.append("\t\t\t\tbreak;")
        out.append("\t\t\tdefault:")
        out.append("\t\t\t\tr.skip(wire);")
        out.append("\t\t\t\tbreak;")
        out.append("\t\t}")
        out.append("\t}")
        out.append("\treturn msg;")
        out.append("}")
        out.append("")

    return "\n".join(out)


def main() -> int:
    ap = argparse.ArgumentParser(description="Generate C3 and JS Protobuf/gRPC code from proto3")
    ap.add_argument("proto", help="Path to .proto file")
    ap.add_argument("--c3-out", help="Output directory for <stem>_pb.c3 and <stem>_grpc.c3")
    ap.add_argument("--c3-module", default=None, help="C3 module name prefix (default: <stem>_pb / <stem>_grpc)")
    ap.add_argument("--js-out", help="Output file path for JS codec (e.g. proto_gen.js)")
    args = ap.parse_args()

    with open(args.proto, "r", encoding="utf-8") as fh:
        src = fh.read()

    pf = Parser(tokenize(src)).parse()
    stem = os.path.splitext(os.path.basename(args.proto))[0]

    if args.c3_out:
        os.makedirs(args.c3_out, exist_ok=True)
        pb_mod = f"{args.c3_module}::pb" if args.c3_module else f"{stem}_pb"
        grpc_mod = f"{args.c3_module}::rpc" if args.c3_module else f"{stem}_grpc"
        pb_path = os.path.join(args.c3_out, f"{stem}_pb.c3")
        with open(pb_path, "w", encoding="utf-8") as fh:
            fh.write(gen_c3_pb(pf, pb_mod, args.proto))
        print(f"wrote {pb_path}")
        if pf.services:
            grpc_path = os.path.join(args.c3_out, f"{stem}_grpc.c3")
            with open(grpc_path, "w", encoding="utf-8") as fh:
                fh.write(gen_c3_grpc(pf, pb_mod, grpc_mod, args.proto))
            print(f"wrote {grpc_path}")

    if args.js_out:
        out_dir = os.path.dirname(os.path.abspath(args.js_out))
        os.makedirs(out_dir, exist_ok=True)
        with open(args.js_out, "w", encoding="utf-8") as fh:
            fh.write(gen_js(pf))
        print(f"wrote {args.js_out}")

    return 0


if __name__ == "__main__":
    sys.exit(main())
