// Shared Vulkan and Direct3D pass decoder and uniform layout.
Uniform values[256];
unsigned uniforms, ops, draws, uploads, width, height;
bool presented;

// The build tool emits a base64 module with fixed-width reflection
// records and the SPIR-V or HLSL payload. No guest pointers survive this call.
struct Module {
    uint8_t *bytes = nullptr, *data = nullptr;
    unsigned size = 0;
    ~Module() { free(bytes); }
    bool decode(const uint16_t *text, int len, const char *magic) {
        if (len < 24 || len > 262144 || len % 4)
            return false;
        bytes = (uint8_t *)malloc(len);
        if (!bytes)
            return false;

        unsigned bits = 0, count = 0, n = 0;
        for (int i = 0; i < len; i++) {
            unsigned c = text[i];
            if (c == '=')
                break;
            int val = c >= 'A' && c <= 'Z'   ? c - 'A'
                      : c >= 'a' && c <= 'z' ? c - 'a' + 26
                      : c >= '0' && c <= '9' ? c - '0' + 52
                      : c == '+'             ? 62
                      : c == '/'             ? 63
                                             : -1;
            if (val < 0)
                return false;
            bits = (bits << 6) | val;
            count += 6;
            if (count >= 8) {
                count -= 8;
                bytes[n++] = bits >> count;
            }
        }
        if (n < 8 || memcmp(bytes, magic, 4) || bytes[5] > 64 || bytes[6] > 8)
            return false;
        static_assert(sizeof(Field) == 40);
        unsigned header = 8 + sizeof(Field) * (bytes[5] + bytes[6]);
        if (n < header + 20)
            return false;
        data = bytes + header;
        size = n - header;
        return true;
    }
};
const float *value(const char *name) {
    for (unsigned i = uniforms; i > 0; i--)
        if (!strcmp(name, values[i - 1].name))
            return values[i - 1].v;
    return nullptr;
}
bool fill(Shader &s, Image &t, unsigned slice, unsigned offset) {
    auto dst = (uint8_t *)inputs.mapped + offset;
    memset(dst, 0, 4096);
    for (unsigned i = 0; i < s.numeric; i++) {
        auto &f = s.fields[i];
        float builtin[4] = {};
        auto v = value(f.name);
        if (!strcmp(f.name, "slice")) {
            builtin[0] = slice;
            v = builtin;
        }
        if (!strcmp(f.name, "resolution")) {
            builtin[0] = t.w;
            builtin[1] = t.h;
            v = builtin;
        }
        if (!strcmp(f.name, "texel")) {
            builtin[0] = 1.f / t.w;
            builtin[1] = 1.f / t.h;
            builtin[2] = 1.f / t.d;
            v = builtin;
        }
        if (!v)
            continue;
        if (f.type == 5) {
            if (*v < -2147483648.f || *v >= 2147483648.f)
                return false;
            int x = *v;
            memcpy(dst + f.offset, &x, 4);
        } else
            memcpy(dst + f.offset, v, 4 * f.type);
    }
    return true;
}
void frame(unsigned w, unsigned h) {
    width = w;
    height = h;
    uniforms = ops = draws = uploads = 0;
    presented = false;
}
bool encode(int op, int slot, const void *data, int len, float x, float y, float z, float w) {
    if (slot < 0 || slot > 7 || len < 0 || ++ops > 256 || !width || !height || width > 2048 ||
        height > 2048)
        return false;
    if (ops == 1)
        for (unsigned i = 0; i <= 8; i++) {
            auto &t = textures[i];
            if ((i == 8 || t.image) && !t.volume && (t.w != width || t.h != height) &&
                !texture(i, width, height, 1, 4, nullptr, 0, false))
                return false;
        }
    if (op == 0 || op == 6)
        return shader(programs[slot], op == 6, (const uint16_t *)data, len);
    if (op == 3) {
        if (len < 1 || len > 96)
            return false;
        auto &u = values[uniforms++];
        u = {{}, {x, y, z, w}};
        for (int j = 0; j < len; j++) {
            auto ch = ((const uint16_t *)data)[j];
            if (!ch || ch > 127)
                return false;
            u.name[j] = char(ch);
        }
        return true;
    }
    if (op == 5) {
        presented = readback.mapped != nullptr;
        return true;
    }
    if ((op == 1 || op == 7) && (uploads += len) > 8388608)
        return false;
    float params[] = {x, y, z, w};
    for (float v : params)
        if (v < -4194304 || v > 4194304 || truncf(v) != v)
            return false;
    if (op == 1)
        return texture(slot, x, y, z, w, data, len, true);
    if (op == 2)
        return texture(slot, width, height, 1, 4, nullptr, 0, false);
    if (op == 4)
        return draw(slot, x, y, z, w);
    if (op == 7) {
        if (y < 1 || y > 4 || z < 0 || z > 4 || x < y + z || x > 63 || !len || len % (4 * int(x)))
            return false;
        return instances(slot, data, len, x, y, z);
    }
    return false;
}
