// Zero-dependency pure-JS WebAssembly binary interface reader.
// Reads magic/version + Type (1) + Import (2) + Export (7) + Custom `name` (0) sections
// with strict LEB128 and section bounds checking.
// Works in any JS runtime (even where `WebAssembly.Module.exports` is unavailable).

const WASM_MAGIC = [0x00, 0x61, 0x73, 0x6d];
const WASM_VERSION = [0x01, 0x00, 0x00, 0x00];

const IMPORT_EXPORT_KINDS = new Map([
  [0x00, 'function'],
  [0x01, 'table'],
  [0x02, 'memory'],
  [0x03, 'global'],
  [0x04, 'tag'],
]);

const VALTYPE_NAMES = new Map([
  [0x7f, 'i32'],
  [0x7e, 'i64'],
  [0x7d, 'f32'],
  [0x7c, 'f64'],
  [0x7b, 'v128'],
  [0x74, 'nullexnref'],
  [0x73, 'nullfuncref'],
  [0x72, 'nullexternref'],
  [0x71, 'none'],
  [0x70, 'funcref'],
  [0x6f, 'externref'],
  [0x6e, 'anyref'],
  [0x6d, 'eqref'],
  [0x6c, 'i31ref'],
  [0x6b, 'structref'],
  [0x6a, 'arrayref'],
  [0x69, 'exnref'],
]);

const utf8Decoder = new TextDecoder('utf-8', { fatal: true });

function toUint8Array(bytes) {
  if (bytes instanceof Uint8Array) return bytes;
  if (bytes instanceof ArrayBuffer) return new Uint8Array(bytes);
  if (ArrayBuffer.isView(bytes)) {
    return new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  }
  throw new TypeError('parseWasmInterface: expected Uint8Array, ArrayBuffer, or ArrayBufferView');
}

class BinaryReader {
  constructor(bytes) {
    this.bytes = bytes;
    this.pos = 0;
    this.limit = bytes.length;
  }

  readU8() {
    if (this.pos >= this.limit) {
      throw new RangeError(`parseWasmInterface: unexpected EOF at byte ${this.pos} (limit ${this.limit})`);
    }
    return this.bytes[this.pos++];
  }

  readU32() {
    let result = 0;
    let shift = 0;
    for (let i = 0; i < 5; i++) {
      const byte = this.readU8();
      if (i === 4) {
        if ((byte & 0x80) !== 0 || (byte & 0xf0) !== 0) {
          throw new RangeError(`parseWasmInterface: invalid u32 LEB128 overflow near byte ${this.pos - 1}`);
        }
      }
      result |= (byte & 0x7f) << shift;
      if ((byte & 0x80) === 0) {
        return result >>> 0;
      }
      shift += 7;
    }
    throw new RangeError(`parseWasmInterface: unterminated u32 LEB128 near byte ${this.pos}`);
  }

  readU64() {
    let result = 0n;
    let shift = 0n;
    for (let i = 0; i < 10; i++) {
      const byte = this.readU8();
      if (i === 9) {
        if ((byte & 0x80) !== 0 || (byte & 0xfe) !== 0) {
          throw new RangeError(`parseWasmInterface: invalid u64 LEB128 overflow near byte ${this.pos - 1}`);
        }
      }
      result |= BigInt(byte & 0x7f) << shift;
      if ((byte & 0x80) === 0) {
        return result;
      }
      shift += 7n;
    }
    throw new RangeError(`parseWasmInterface: unterminated u64 LEB128 near byte ${this.pos}`);
  }

  readS33() {
    let result = 0;
    let shift = 0;
    for (let i = 0; i < 5; i++) {
      const byte = this.readU8();
      if (i === 4 && (byte & 0x80) !== 0) {
        throw new RangeError(`parseWasmInterface: invalid s33 LEB128 overflow near byte ${this.pos - 1}`);
      }
      result |= (byte & 0x7f) << shift;
      shift += 7;
      if ((byte & 0x80) === 0) {
        if (shift < 32 && (byte & 0x40) !== 0) {
          result |= ~0 << shift;
        }
        return result;
      }
    }
    throw new RangeError(`parseWasmInterface: unterminated s33 LEB128 near byte ${this.pos}`);
  }

  readBytes(len) {
    if (len < 0 || len > this.limit - this.pos) {
      throw new RangeError(
        `parseWasmInterface: slice of ${len} bytes exceeds bounds at byte ${this.pos} (limit ${this.limit})`,
      );
    }
    const slice = this.bytes.subarray(this.pos, this.pos + len);
    this.pos += len;
    return slice;
  }

  readName() {
    const len = this.readU32();
    const slice = this.readBytes(len);
    try {
      return utf8Decoder.decode(slice);
    } catch {
      throw new RangeError(`parseWasmInterface: invalid UTF-8 name at byte ${this.pos - len}`);
    }
  }

  readValType() {
    const b = this.readU8();
    if (b === 0x63 || b === 0x64) {
      const ht = this.readS33();
      return b === 0x63 ? `ref null ${ht}` : `ref ${ht}`;
    }
    const named = VALTYPE_NAMES.get(b);
    if (!named) {
      throw new RangeError(`parseWasmInterface: unknown valtype 0x${b.toString(16)} at byte ${this.pos - 1}`);
    }
    return named;
  }

  readRefType() {
    return this.readValType();
  }

  readLimits() {
    const flags = this.readU8();
    const hasMax = (flags & 0x01) !== 0;
    const is64 = (flags & 0x04) !== 0;
    const hasCustomPageSize = (flags & 0x08) !== 0;
    if ((flags & ~0x0f) !== 0) {
      throw new RangeError(`parseWasmInterface: invalid limits flags 0x${flags.toString(16)} at byte ${this.pos - 1}`);
    }
    if (is64) {
      this.readU64();
      if (hasMax) this.readU64();
    } else {
      this.readU32();
      if (hasMax) this.readU32();
    }
    if (hasCustomPageSize) {
      this.readU32();
    }
  }
}

function readFieldType(r) {
  const b = r.readU8();
  if (b !== 0x78 && b !== 0x77) {
    // Back up one byte and decode full valtype
    r.pos -= 1;
    r.readValType();
  }
  const mut = r.readU8();
  if (mut !== 0x00 && mut !== 0x01) {
    throw new RangeError(`parseWasmInterface: invalid field mutability 0x${mut.toString(16)}`);
  }
}

function readCompType(r) {
  const tag = r.readU8();
  if (tag === 0x60) {
    const paramCount = r.readU32();
    const params = new Array(paramCount);
    for (let i = 0; i < paramCount; i++) params[i] = r.readValType();
    const resultCount = r.readU32();
    const results = new Array(resultCount);
    for (let i = 0; i < resultCount; i++) results[i] = r.readValType();
    return { kind: 'func', params, results };
  }
  if (tag === 0x5f) {
    const fieldCount = r.readU32();
    for (let i = 0; i < fieldCount; i++) readFieldType(r);
    return { kind: 'struct' };
  }
  if (tag === 0x5e) {
    readFieldType(r);
    return { kind: 'array' };
  }
  throw new RangeError(`parseWasmInterface: unsupported type constructor 0x${tag.toString(16)} at byte ${r.pos - 1}`);
}

function readSubType(r) {
  const tag = r.bytes[r.pos];
  if (tag === 0x50 || tag === 0x4f) {
    r.readU8();
    const superCount = r.readU32();
    for (let i = 0; i < superCount; i++) r.readU32();
  }
  return readCompType(r);
}

function parseTypeSection(r, types) {
  const count = r.readU32();
  for (let i = 0; i < count; i++) {
    if (r.pos < r.limit && r.bytes[r.pos] === 0x4e) {
      r.readU8();
      const recCount = r.readU32();
      for (let j = 0; j < recCount; j++) {
        types.push(readSubType(r));
      }
    } else {
      types.push(readSubType(r));
    }
  }
}

function parseImportSection(r, imports) {
  const count = r.readU32();
  for (let i = 0; i < count; i++) {
    const module = r.readName();
    const name = r.readName();
    const kindByte = r.readU8();
    const kind = IMPORT_EXPORT_KINDS.get(kindByte);
    if (!kind) {
      throw new RangeError(`parseWasmInterface: unknown import kind 0x${kindByte.toString(16)} at byte ${r.pos - 1}`);
    }
    let typeIndex = null;
    if (kind === 'function') {
      typeIndex = r.readU32();
    } else if (kind === 'table') {
      r.readRefType();
      r.readLimits();
    } else if (kind === 'memory') {
      r.readLimits();
    } else if (kind === 'global') {
      r.readValType();
      const mut = r.readU8();
      if (mut !== 0x00 && mut !== 0x01) {
        throw new RangeError(`parseWasmInterface: invalid global mutability 0x${mut.toString(16)}`);
      }
    } else if (kind === 'tag') {
      const attr = r.readU8();
      if (attr !== 0x00) {
        throw new RangeError(`parseWasmInterface: invalid tag attribute 0x${attr.toString(16)}`);
      }
      typeIndex = r.readU32();
    }
    imports.push({ module, name, kind, typeIndex });
  }
}

function parseExportSection(r, exportsList) {
  const count = r.readU32();
  for (let i = 0; i < count; i++) {
    const name = r.readName();
    const kindByte = r.readU8();
    const kind = IMPORT_EXPORT_KINDS.get(kindByte);
    if (!kind) {
      throw new RangeError(`parseWasmInterface: unknown export kind 0x${kindByte.toString(16)} at byte ${r.pos - 1}`);
    }
    const index = r.readU32();
    exportsList.push({ name, kind, index });
  }
}

function parseNameCustomSection(r, sectionEnd, funcNames) {
  while (r.pos < sectionEnd) {
    const subId = r.readU8();
    const subSize = r.readU32();
    if (subSize > sectionEnd - r.pos) {
      throw new RangeError(
        `parseWasmInterface: name subsection ${subId} size ${subSize} exceeds section end ${sectionEnd}`,
      );
    }
    const subEnd = r.pos + subSize;
    if (subId === 1) {
      const prevLimit = r.limit;
      r.limit = subEnd;
      try {
        const count = r.readU32();
        for (let i = 0; i < count; i++) {
          const funcIndex = r.readU32();
          const funcName = r.readName();
          funcNames.set(funcIndex, funcName);
        }
      } finally {
        r.limit = prevLimit;
      }
    }
    r.pos = subEnd;
  }
}

/**
 * Parse a WebAssembly binary's public interface (Type, Import, Export, and `name` custom sections)
 * in pure JS with zero dependencies and strict LEB128/section bounds checking.
 *
 * @param {Uint8Array | ArrayBuffer | ArrayBufferView} bytes
 * @returns {{
 *   imports: Array<{ module: string, name: string, kind: 'function' | 'table' | 'memory' | 'global' | 'tag', typeIndex: number | null }>,
 *   exports: Array<{ name: string, kind: 'function' | 'table' | 'memory' | 'global' | 'tag', index: number }>,
 *   funcNames: Map<number, string>,
 *   types: Array<{ kind: 'func', params: string[], results: string[] } | { kind: 'struct' | 'array' }>
 * }}
 */
export function parseWasmInterface(bytes) {
  const buf = toUint8Array(bytes);
  if (buf.length < 8) {
    throw new RangeError(`parseWasmInterface: module too short (${buf.length} bytes, minimum 8)`);
  }
  for (let i = 0; i < 4; i++) {
    if (buf[i] !== WASM_MAGIC[i]) {
      throw new Error('parseWasmInterface: invalid WebAssembly magic header (expected \\0asm)');
    }
  }
  for (let i = 0; i < 4; i++) {
    if (buf[4 + i] !== WASM_VERSION[i]) {
      throw new Error(
        `parseWasmInterface: unsupported WebAssembly binary version [${buf[4]}, ${buf[5]}, ${buf[6]}, ${buf[7]}]`,
      );
    }
  }

  const r = new BinaryReader(buf);
  r.pos = 8;

  const types = [];
  const imports = [];
  const exportsList = [];
  const funcNames = new Map();

  while (r.pos < buf.length) {
    r.limit = buf.length;
    const sectionId = r.readU8();
    if (sectionId > 13) {
      throw new RangeError(`parseWasmInterface: unknown section id ${sectionId} at byte ${r.pos - 1}`);
    }
    const sectionSize = r.readU32();
    if (sectionSize > buf.length - r.pos) {
      throw new RangeError(
        `parseWasmInterface: section ${sectionId} size ${sectionSize} exceeds module length ${buf.length} at byte ${r.pos}`,
      );
    }
    const sectionEnd = r.pos + sectionSize;
    r.limit = sectionEnd;

    if (sectionId === 0) {
      const customName = r.readName();
      if (customName === 'name') {
        parseNameCustomSection(r, sectionEnd, funcNames);
      }
    } else if (sectionId === 1) {
      parseTypeSection(r, types);
      if (r.pos !== sectionEnd) {
        throw new RangeError(`parseWasmInterface: trailing bytes in Type section (${sectionEnd - r.pos} unread)`);
      }
    } else if (sectionId === 2) {
      parseImportSection(r, imports);
      if (r.pos !== sectionEnd) {
        throw new RangeError(`parseWasmInterface: trailing bytes in Import section (${sectionEnd - r.pos} unread)`);
      }
    } else if (sectionId === 7) {
      parseExportSection(r, exportsList);
      if (r.pos !== sectionEnd) {
        throw new RangeError(`parseWasmInterface: trailing bytes in Export section (${sectionEnd - r.pos} unread)`);
      }
    }

    r.pos = sectionEnd;
  }

  return {
    imports,
    exports: exportsList,
    funcNames,
    types,
  };
}

export default parseWasmInterface;
