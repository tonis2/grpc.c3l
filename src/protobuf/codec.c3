<*
 Compile-time reflection Protobuf v3 codec for C3 structs.

 Tag struct and oneof-union fields with `@PbField(n)` (or `@PbSint(n)` / `@PbFixed(n)`)
 and inline oneof unions with `@PbOneof`, then encode, marshal, decode, and free without
 hand-written per-field serialization code:

 ```c3
 struct Tag
 {
 	String key @PbField(1);
 	String value @PbField(2);
 }

 char[] wire = pb::marshal(mem, &tag);
 Tag decoded = pb::decode{Tag}(wire, mem)!;
 defer pb::free_msg(mem, &decoded);
 ```
*>
module grpc::pb;

<* Tag a struct or oneof-union field with its Protobuf field number using default wire encoding. *>
attrmacro @PbField(number) = @tag("pb_field", number);

<* Tag a signed integer field as ZigZag-encoded sint32 or sint64. *>
attrmacro @PbSint(number) = @tag("pb_field", number), @tag("pb_wire", "sint");

<* Tag a 32-bit or 64-bit integer field as fixed32, sfixed32, fixed64, or sfixed64. *>
attrmacro @PbFixed(number) = @tag("pb_field", number), @tag("pb_wire", "fixed");

<* Tag an inline union member as a Protobuf oneof paired with a sibling `<name>_case` enum. *>
attrmacro @PbOneof = @tag("pb_oneof", true);

<*
 Check at compile time whether a type is a Protobuf message struct.

 @param $Type : "Type to inspect"

 @return "True when $Type is a struct"
*>
macro bool is_message($Type) @const
{
	return $Type::kind == TypeKind.STRUCT;
}

<*
 Check at compile time whether a message or field type owns heap allocations after decode().

 @param $Type : "Type to inspect"

 @return "True when decoding $Type can allocate memory"
*>
macro bool has_allocations($Type) @const
{
	$if $Type == String || $Type == char[]:
		return true;
	$endif
	$if $Type::kind == TypeKind.SLICE:
		return true;
	$endif
	$if $Type::kind == TypeKind.STRUCT:
		$foreach $m : $Type::members:
			$if $m.has_tag("pb_field"):
				$if has_allocations($Typefrom($m.type)):
					return true;
				$endif
			$endif
			$if $m.has_tag("pb_oneof"):
				$foreach $om : $Typefrom($m.type)::members:
					$if $om.has_tag("pb_field"):
						$if has_allocations($Typefrom($om.type)):
							return true;
						$endif
					$endif
				$endforeach
			$endif
		$endforeach
	$endif
	return false;
}

<*
 Encode a tagged Protobuf message struct into enc.

 @param [&inout] enc : "Destination PbEncoder"
 @param [&in] msg_ptr : "Pointer to a struct with @PbField/@PbOneof tags"
 @require $Typeof(msg_ptr)::kind == TypeKind.POINTER && is_message($Typeof(*msg_ptr)) : "Expected pointer to a Protobuf struct"
*>
macro void encode(PbEncoder* enc, msg_ptr)
{
	encode_msg{$Typeof(*msg_ptr)}(enc, msg_ptr);
}

<*
 Serialize a tagged Protobuf message struct into a freshly allocated byte slice.

 @param [&inout] allocator : "Owns the returned byte slice"
 @param [&in] msg_ptr : "Pointer to a struct with @PbField/@PbOneof tags"
 @require $Typeof(msg_ptr)::kind == TypeKind.POINTER && is_message($Typeof(*msg_ptr)) : "Expected pointer to a Protobuf struct"

 @return "Encoded Protobuf wire bytes; caller frees via alloc::free(allocator, bytes.ptr)"
*>
macro char[] marshal(Allocator allocator, msg_ptr)
{
	return marshal_msg{$Typeof(*msg_ptr)}(allocator, msg_ptr);
}

<*
 Release all strings, byte slices, repeated slices, and submessages owned by a decoded message.

 @param [&inout] allocator : "Allocator passed to decode()"
 @param [&inout] msg_ptr : "Pointer to the message to release"
 @require $Typeof(msg_ptr)::kind == TypeKind.POINTER && is_message($Typeof(*msg_ptr)) : "Expected pointer to a Protobuf struct"
*>
macro void free_msg(Allocator allocator, msg_ptr)
{
	free_msg_impl{$Typeof(*msg_ptr)}(allocator, msg_ptr);
}

<*
 Decode a Protobuf v3 message of type Msg from wire bytes.

 @param [in] data : "Wire bytes to parse"
 @param [&inout] allocator : "Owns decoded strings, byte slices, and repeated slices"
 @require is_message(Msg) : "Msg must be a struct type"

 @return "Decoded message; caller releases via pb::free_msg(allocator, &msg)"
 @return? TRUNCATED, INVALID_VARINT, INVALID_TAG, INVALID_WIRE_TYPE, DEPTH_LIMIT_EXCEEDED
*>
fn Msg? decode(char[] data, Allocator allocator) <Msg>
{
	Msg msg;
	decode_into{Msg}(data, allocator, &msg, 0)!;
	return msg;
}

<*
 Serialize a message of type Msg into a freshly allocated byte slice.

 @param [&inout] allocator : "Owns the returned byte slice"
 @param [&in] msg : "Message to serialize"
 @require is_message(Msg) : "Msg must be a struct type"

 @return "Encoded Protobuf wire bytes; caller frees via alloc::free(allocator, bytes.ptr)"
*>
fn char[] marshal_msg(Allocator allocator, Msg* msg) <Msg>
{
	PbEncoder enc;
	enc.init(allocator, 64);
	defer enc.free();
	encode_msg{Msg}(&enc, msg);
	char[] view = enc.bytes();
	if (view.len == 0) return {};
	char[] copy = alloc::new_array(allocator, char, view.len);
	mem::copy(copy.ptr, view.ptr, view.len);
	return copy;
}

<*
 Encode a message of type Msg into an existing PbEncoder.

 @param [&inout] enc : "Destination PbEncoder"
 @param [&in] msg : "Message to encode"
 @require is_message(Msg) : "Msg must be a struct type"
*>
fn void encode_msg(PbEncoder* enc, Msg* msg) <Msg>
{
	$foreach $m : Msg::members:
		$if $m.has_tag("pb_field"):
		{
			uint fnum = (uint)$m.get_tag("pb_field");
			var $FieldType = $Typefrom($m.type);
			var $wire = "";
			$if $m.has_tag("pb_wire"):
				$wire = (String)$m.get_tag("pb_wire");
			$endif

			$switch:
				$case $FieldType::kind == TypeKind.SLICE && $FieldType != char[]:
					encode_repeated_field{$FieldType::inner}(enc, fnum, msg.$eval($m.name), $wire);
				$case $FieldType::kind == TypeKind.STRUCT:
					$if $defined(msg.$eval("has_" +++ $m.name)):
						if (msg.$eval("has_" +++ $m.name))
						{
							encode_submessage{$FieldType}(enc, fnum, &msg.$eval($m.name), true);
						}
					$else
						encode_submessage{$FieldType}(enc, fnum, &msg.$eval($m.name), false);
					$endif
				$default:
					write_scalar_field{$FieldType}(enc, fnum, msg.$eval($m.name), $wire, false);
			$endswitch
		}
		$endif

		$if $m.has_tag("pb_oneof"):
		{
			var $case_field = $m.name +++ "_case";
			var $CaseType = $Typeof(msg.$eval($case_field));
			$foreach $idx, $om : $Typefrom($m.type)::members:
				$if $om.has_tag("pb_field"):
				{
					if (msg.$eval($case_field) == $CaseType::from_ordinal($idx + 1))
					{
						uint onum = (uint)$om.get_tag("pb_field");
						var $BranchType = $Typefrom($om.type);
						var $owire = "";
						$if $om.has_tag("pb_wire"):
							$owire = (String)$om.get_tag("pb_wire");
						$endif

						$if $BranchType::kind == TypeKind.STRUCT:
							encode_submessage{$BranchType}(enc, onum, &msg.$eval($m.name).$eval($om.name), true);
						$else
							write_scalar_field{$BranchType}(enc, onum, msg.$eval($m.name).$eval($om.name), $owire, true);
						$endif
					}
				}
				$endif
			$endforeach
		}
		$endif
	$endforeach
}

<*
 Release all heap allocations owned by msg and reset freed fields to empty/default.

 @param [&inout] allocator : "Allocator passed to decode()"
 @param [&inout] msg : "Message to free"
 @require is_message(Msg) : "Msg must be a struct type"
*>
fn void free_msg_impl(Allocator allocator, Msg* msg) <Msg>
{
	$if !has_allocations(Msg):
		(void)allocator;
		(void)msg;
		return;
	$else
		$foreach $m : Msg::members:
			$if $m.has_tag("pb_field"):
			{
				var $FieldType = $Typefrom($m.type);
				$switch:
					$case $FieldType::kind == TypeKind.SLICE && $FieldType != char[]:
						free_repeated_field{$FieldType::inner}(allocator, &msg.$eval($m.name));
					$case $FieldType == String:
						if (msg.$eval($m.name).len > 0) msg.$eval($m.name).free(allocator);
						msg.$eval($m.name) = "";
					$case $FieldType == char[]:
						if (msg.$eval($m.name).len > 0) alloc::free(allocator, msg.$eval($m.name).ptr);
						msg.$eval($m.name) = {};
					$case $FieldType::kind == TypeKind.STRUCT && has_allocations($FieldType):
						$if $defined(msg.$eval("has_" +++ $m.name)):
							if (msg.$eval("has_" +++ $m.name)) free_msg_impl{$FieldType}(allocator, &msg.$eval($m.name));
							msg.$eval("has_" +++ $m.name) = false;
						$else
							free_msg_impl{$FieldType}(allocator, &msg.$eval($m.name));
						$endif
				$endswitch
			}
			$endif

			$if $m.has_tag("pb_oneof"):
			{
				free_oneof_field(allocator, msg, $m);
			}
			$endif
		$endforeach
	$endif
}

<* Return true when a scalar or enum type is eligible for proto3 packed repeated encoding. *>
macro bool is_packable($Type) @const @local
{
	$if $Type == String || $Type == char[]:
		return false;
	$endif
	$switch $Type::kind:
		$case BOOL:
		$case SIGNED_INT:
		$case UNSIGNED_INT:
		$case FLOAT:
		$case CONSTDEF:
			return true;
		$default:
			return false;
	$endswitch
}

<* Return the expected Protobuf wire type for a singular scalar, enum, string, bytes, or struct. *>
macro WireType expected_wire_type($Type, String $wire) @const @local
{
	$switch:
		$case $Type == String || $Type == char[] || $Type::kind == TypeKind.STRUCT:
			return LEN;
		$case $Type == float:
			return FIXED32;
		$case $Type == double:
			return FIXED64;
		$case $Type == bool || $Type::kind == TypeKind.CONSTDEF:
			return VARINT;
		$case ($Type == int || $Type == uint) && $wire == "fixed":
			return FIXED32;
		$case ($Type == long || $Type == ulong) && $wire == "fixed":
			return FIXED64;
		$default:
			return VARINT;
	$endswitch
}

<* Encode an embedded submessage into a child PbEncoder and write it as a LEN field. *>
fn void encode_submessage(PbEncoder* enc, uint fnum, SubMsg* sub_msg, bool emit_empty) <SubMsg> @local
{
	PbEncoder sub;
	sub.init(enc.buf.allocator, 64);
	defer sub.free();
	encode_msg{SubMsg}(&sub, sub_msg);
	enc.write_message(fnum, sub.bytes(), emit_empty);
}

<* Write one singular scalar, enum, string, or bytes field. *>
macro void write_scalar_field(PbEncoder* enc, uint fnum, val, String $wire, bool emit_default) <FieldType> @local
{
	$switch:
		$case FieldType == double:
			enc.write_double(fnum, val, emit_default);
		$case FieldType == float:
			enc.write_float(fnum, val, emit_default);
		$case FieldType == bool:
			enc.write_bool(fnum, val, emit_default);
		$case FieldType == String:
			enc.write_string(fnum, val, emit_default);
		$case FieldType == char[]:
			enc.write_bytes(fnum, val, emit_default);
		$case FieldType::kind == TypeKind.CONSTDEF:
			enc.write_enum(fnum, (int)val, emit_default);
		$case FieldType == int:
			$switch:
				$case $wire == "sint":
					enc.write_sint32(fnum, val, emit_default);
				$case $wire == "fixed":
					enc.write_sfixed32(fnum, val, emit_default);
				$default:
					enc.write_int32(fnum, val, emit_default);
			$endswitch
		$case FieldType == long:
			$switch:
				$case $wire == "sint":
					enc.write_sint64(fnum, val, emit_default);
				$case $wire == "fixed":
					enc.write_sfixed64(fnum, val, emit_default);
				$default:
					enc.write_int64(fnum, val, emit_default);
			$endswitch
		$case FieldType == uint:
			$if $wire == "fixed":
				enc.write_fixed32(fnum, val, emit_default);
			$else
				enc.write_uint32(fnum, val, emit_default);
			$endif
		$case FieldType == ulong:
			$if $wire == "fixed":
				enc.write_fixed64(fnum, val, emit_default);
			$else
				enc.write_uint64(fnum, val, emit_default);
			$endif
		$default:
			$error "Unsupported Protobuf scalar field type";
	$endswitch
}

<* Write one untagged scalar or enum element into a packed LEN sub-buffer. *>
macro void write_packed_elem(PbEncoder* sub, val, String $wire) <Elem> @local
{
	$switch:
		$case Elem == double:
			sub.write_raw_fixed64(bitcast(val, ulong));
		$case Elem == float:
			sub.write_raw_fixed32(bitcast(val, uint));
		$case Elem == bool:
			sub.write_varint(val ? 1 : 0);
		$case Elem::kind == TypeKind.CONSTDEF:
			sub.write_varint((ulong)(long)(int)val);
		$case Elem == int:
			$switch:
				$case $wire == "sint":
					sub.write_varint((ulong)zigzag_encode32(val));
				$case $wire == "fixed":
					sub.write_raw_fixed32((uint)val);
				$default:
					sub.write_varint((ulong)(long)val);
			$endswitch
		$case Elem == long:
			$switch:
				$case $wire == "sint":
					sub.write_varint(zigzag_encode64(val));
				$case $wire == "fixed":
					sub.write_raw_fixed64((ulong)val);
				$default:
					sub.write_varint((ulong)val);
			$endswitch
		$case Elem == uint:
			$if $wire == "fixed":
				sub.write_raw_fixed32(val);
			$else
				sub.write_varint((ulong)val);
			$endif
		$case Elem == ulong:
			$if $wire == "fixed":
				sub.write_raw_fixed64(val);
			$else
				sub.write_varint(val);
			$endif
		$default:
			$error "Unsupported packed Protobuf element type";
	$endswitch
}

<* Encode a repeated field using proto3 packed wire format for packable types. *>
macro void encode_repeated_field(PbEncoder* enc, uint fnum, Elem[] values, String $wire) <Elem> @local
{
	if (values.len == 0) return;
	$switch:
		$case Elem == float:
			enc.write_packed_float(fnum, values);
		$case Elem == double:
			enc.write_packed_double(fnum, values);
		$case Elem == ulong && $wire == "":
			enc.write_packed_uint64(fnum, values);
		$case Elem == uint && $wire == "":
			enc.write_packed_uint32(fnum, values);
		$case Elem == int && $wire == "":
			enc.write_packed_int32(fnum, values);
		$case is_packable(Elem):
			PbEncoder sub;
			sub.init(enc.buf.allocator, values.len * 4);
			defer sub.free();
			foreach (v : values) write_packed_elem{Elem}(&sub, v, $wire);
			enc.write_message(fnum, sub.bytes(), false);
		$case Elem == String:
			foreach (v : values) enc.write_string(fnum, v, true);
		$case Elem == char[]:
			foreach (v : values) enc.write_bytes(fnum, v, true);
		$case Elem::kind == TypeKind.STRUCT:
			foreach (&it : values) encode_submessage{Elem}(enc, fnum, it, true);
		$default:
			$error "Unsupported repeated Protobuf element type";
	$endswitch
}

<* Read one scalar or enum value from dec (without reading a tag). *>
macro read_scalar_value(PbDecoder* dec, String $wire) <FieldType> @local
{
	$switch:
		$case FieldType == double:
			return dec.read_double();
		$case FieldType == float:
			return dec.read_float();
		$case FieldType == bool:
			return dec.read_bool();
		$case FieldType::kind == TypeKind.CONSTDEF:
			return (FieldType)dec.read_enum()!;
		$case FieldType == int:
			$switch:
				$case $wire == "sint":
					return dec.read_sint32();
				$case $wire == "fixed":
					return dec.read_sfixed32();
				$default:
					return dec.read_int32();
			$endswitch
		$case FieldType == long:
			$switch:
				$case $wire == "sint":
					return dec.read_sint64();
				$case $wire == "fixed":
					return dec.read_sfixed64();
				$default:
					return dec.read_int64();
			$endswitch
		$case FieldType == uint:
			$if $wire == "fixed":
				return dec.read_fixed32();
			$else
				return dec.read_uint32();
			$endif
		$case FieldType == ulong:
			$if $wire == "fixed":
				return dec.read_fixed64();
			$else
				return dec.read_uint64();
			$endif
		$default:
			$error "Unsupported scalar type for read_scalar_value";
	$endswitch
}

<* Append one element to a heap-backed slice, doubling capacity on growth. *>
fn void slice_push(Allocator allocator, Elem[]* slice, sz* cap, Elem val) <Elem> @local
{
	sz n = slice.len;
	if (n >= *cap)
	{
		sz next = *cap == 0 ? 4 : *cap * 2;
		Elem[] grown = alloc::realloc_array(allocator, slice.ptr, Elem, next);
		*cap = next;
		*slice = grown[:n];
	}
	Elem* base = slice.ptr;
	base[n] = val;
	*slice = base[:n + 1];
}

<* Shrink an over-allocated repeated slice down to its exact element count. *>
fn void slice_shrink(Allocator allocator, Elem[]* slice, sz cap) <Elem> @local
{
	if (slice.len > 0 && slice.len < cap)
	{
		*slice = alloc::realloc_array(allocator, slice.ptr, Elem, slice.len);
	}
}

<* Copy a borrowed wire byte slice into allocator-owned memory. *>
fn char[] copy_bytes(Allocator allocator, char[] raw) @local
{
	if (raw.len == 0) return {};
	char[] cp = alloc::new_array(allocator, char, raw.len);
	mem::copy(cp.ptr, raw.ptr, raw.len);
	return cp;
}

<* Release a repeated slice and all element allocations it owns. *>
fn void free_repeated_field(Allocator allocator, Elem[]* slice) <Elem> @local
{
	$switch:
		$case Elem == String:
			foreach (s : *slice) if (s.len > 0) s.free(allocator);
		$case Elem == char[]:
			foreach (b : *slice) if (b.len > 0) alloc::free(allocator, b.ptr);
		$case Elem::kind == TypeKind.STRUCT && has_allocations(Elem):
			foreach (&it : *slice) free_msg_impl{Elem}(allocator, it);
	$endswitch
	if (slice.len > 0) alloc::free(allocator, slice.ptr);
	*slice = {};
}

<* Release the currently active branch of a @PbOneof union and reset its discriminant to NONE. *>
macro void free_oneof_field(Allocator allocator, msg, $oneof_member) @local
{
	var $case_field = $oneof_member.name +++ "_case";
	var $CaseType = $Typeof(msg.$eval($case_field));
	$foreach $idx, $om : $Typefrom($oneof_member.type)::members:
		$if $om.has_tag("pb_field"):
		{
			var $BranchType = $Typefrom($om.type);
			$if has_allocations($BranchType):
				if (msg.$eval($case_field) == $CaseType::from_ordinal($idx + 1))
				{
					$switch:
						$case $BranchType == String:
							if (msg.$eval($oneof_member.name).$eval($om.name).len > 0)
							{
								msg.$eval($oneof_member.name).$eval($om.name).free(allocator);
							}
						$case $BranchType == char[]:
							if (msg.$eval($oneof_member.name).$eval($om.name).len > 0)
							{
								alloc::free(allocator, msg.$eval($oneof_member.name).$eval($om.name).ptr);
							}
						$case $BranchType::kind == TypeKind.STRUCT:
							free_msg_impl{$BranchType}(allocator, &msg.$eval($oneof_member.name).$eval($om.name));
					$endswitch
				}
			$endif
		}
		$endif
	$endforeach
	msg.$eval($case_field) = $CaseType::from_ordinal(0);
}

<* Decode a single repeated field occurrence (packed or unpacked) into slice. *>
macro void? decode_repeated_occurrence(
	PbDecoder* dec,
	WireType wire_type,
	Allocator allocator,
	Elem[]* slice,
	sz* cap,
	String $wire,
	int depth
) <Elem> @local
{
	$switch:
		$case Elem == String:
			if (wire_type != LEN)
			{
				dec.skip_field(wire_type)!;
				return;
			}
			slice_push{String}(allocator, slice, cap, dec.read_string()!.copy(allocator));
		$case Elem == char[]:
			if (wire_type != LEN)
			{
				dec.skip_field(wire_type)!;
				return;
			}
			slice_push{char[]}(allocator, slice, cap, copy_bytes(allocator, dec.read_bytes()!));
		$case Elem::kind == TypeKind.STRUCT:
			if (wire_type != LEN)
			{
				dec.skip_field(wire_type)!;
				return;
			}
			char[] sub = dec.read_bytes()!;
			Elem child;
			decode_into{Elem}(sub, allocator, &child, depth + 1)!;
			slice_push{Elem}(allocator, slice, cap, child);
		$case is_packable(Elem):
			if (wire_type == LEN)
			{
				PbDecoder sub = dec.read_subdecoder()!;
				while (!sub.eof())
				{
					slice_push{Elem}(allocator, slice, cap, read_scalar_value{Elem}(&sub, $wire)!);
				}
			}
			else if (wire_type == expected_wire_type(Elem, $wire))
			{
				slice_push{Elem}(allocator, slice, cap, read_scalar_value{Elem}(dec, $wire)!);
			}
			else
			{
				dec.skip_field(wire_type)!;
			}
		$default:
			$error "Unsupported repeated Protobuf element type";
	$endswitch
}

<* Decode wire bytes into out with recursion depth tracking. *>
fn void? decode_into(char[] data, Allocator allocator, Msg* out, int depth) <Msg> @local
{
	if (depth > MAX_SKIP_DEPTH) return DEPTH_LIMIT_EXCEEDED~;
	$if has_allocations(Msg):
		defer catch free_msg_impl{Msg}(allocator, out);
	$endif

	const sz NUM_MEMBERS = Msg::members.len > 0 ? Msg::members.len : 1;
	sz[NUM_MEMBERS] caps;

	PbDecoder dec = decoder_init(data);
	while FIELD: (!dec.eof())
	{
		PbTag tag = dec.next_tag()!;

		$foreach $mi, $m : Msg::members:
			$if $m.has_tag("pb_field"):
				if (tag.field_number == (uint)$m.get_tag("pb_field"))
				{
					var $FieldType = $Typefrom($m.type);
					var $wire = "";
					$if $m.has_tag("pb_wire"):
						$wire = (String)$m.get_tag("pb_wire");
					$endif

					$switch:
						$case $FieldType::kind == TypeKind.SLICE && $FieldType != char[]:
							decode_repeated_occurrence{$FieldType::inner}(
								&dec, tag.wire_type, allocator, &out.$eval($m.name), &caps[$mi], $wire, depth)!;
						$case $FieldType::kind == TypeKind.STRUCT:
							if (tag.wire_type != LEN)
							{
								dec.skip_field(tag.wire_type)!;
								continue FIELD;
							}
							char[] sub = dec.read_bytes()!;
							$if has_allocations($FieldType):
								$if $defined(out.$eval("has_" +++ $m.name)):
									if (out.$eval("has_" +++ $m.name))
									{
										free_msg_impl{$FieldType}(allocator, &out.$eval($m.name));
									}
								$else
									free_msg_impl{$FieldType}(allocator, &out.$eval($m.name));
								$endif
							$endif
							$FieldType child;
							decode_into{$FieldType}(sub, allocator, &child, depth + 1)!;
							out.$eval($m.name) = child;
							$if $defined(out.$eval("has_" +++ $m.name)):
								out.$eval("has_" +++ $m.name) = true;
							$endif
						$case $FieldType == String:
							if (tag.wire_type != LEN)
							{
								dec.skip_field(tag.wire_type)!;
								continue FIELD;
							}
							if (out.$eval($m.name).len > 0) out.$eval($m.name).free(allocator);
							out.$eval($m.name) = dec.read_string()!.copy(allocator);
						$case $FieldType == char[]:
							if (tag.wire_type != LEN)
							{
								dec.skip_field(tag.wire_type)!;
								continue FIELD;
							}
							if (out.$eval($m.name).len > 0) alloc::free(allocator, out.$eval($m.name).ptr);
							out.$eval($m.name) = copy_bytes(allocator, dec.read_bytes()!);
						$default:
							if (tag.wire_type != expected_wire_type($FieldType, $wire))
							{
								dec.skip_field(tag.wire_type)!;
								continue FIELD;
							}
							out.$eval($m.name) = read_scalar_value{$FieldType}(&dec, $wire)!;
					$endswitch
					continue FIELD;
				}
			$endif

			$if $m.has_tag("pb_oneof"):
			{
				var $case_field = $m.name +++ "_case";
				var $CaseType = $Typeof(out.$eval($case_field));
				$foreach $idx, $om : $Typefrom($m.type)::members:
					$if $om.has_tag("pb_field"):
						if (tag.field_number == (uint)$om.get_tag("pb_field"))
						{
							var $BranchType = $Typefrom($om.type);
							var $owire = "";
							$if $om.has_tag("pb_wire"):
								$owire = (String)$om.get_tag("pb_wire");
							$endif

							if (tag.wire_type != expected_wire_type($BranchType, $owire))
							{
								dec.skip_field(tag.wire_type)!;
								continue FIELD;
							}

							free_oneof_field(allocator, out, $m);

							$switch:
								$case $BranchType::kind == TypeKind.STRUCT:
									char[] sub = dec.read_bytes()!;
									$BranchType child;
									decode_into{$BranchType}(sub, allocator, &child, depth + 1)!;
									out.$eval($m.name).$eval($om.name) = child;
								$case $BranchType == String:
									out.$eval($m.name).$eval($om.name) = dec.read_string()!.copy(allocator);
								$case $BranchType == char[]:
									out.$eval($m.name).$eval($om.name) = copy_bytes(allocator, dec.read_bytes()!);
								$default:
									out.$eval($m.name).$eval($om.name) = read_scalar_value{$BranchType}(&dec, $owire)!;
							$endswitch

							out.$eval($case_field) = $CaseType::from_ordinal($idx + 1);
							continue FIELD;
						}
					$endif
				$endforeach
			}
			$endif
		$endforeach

		dec.skip_field(tag.wire_type)!;
	}

	// Trim repeated slices down to exact element count.
	$foreach $mi, $m : Msg::members:
		$if $m.has_tag("pb_field"):
		{
			var $FieldType = $Typefrom($m.type);
			$if $FieldType::kind == TypeKind.SLICE && $FieldType != char[]:
				slice_shrink{$FieldType::inner}(allocator, &out.$eval($m.name), caps[$mi]);
			$endif
		}
		$endif
	$endforeach
}
