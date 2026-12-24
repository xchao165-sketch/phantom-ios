// phantom/ios/il2cpp.mm — resolve the il2cpp API at runtime.
//
// Two paths, tried in order:
//   1. dlsym -- Unity's iOS link usually leaves the il2cpp_* C symbols exported
//   2. LC_SYMTAB walk of the main executable -- local symbols survive in many
//      release builds even when the dynamic export table was stripped
// No hardcoded addresses, so a game update does not invalidate this file.
#import "phantom.h"
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach-o/nlist.h>
#import <dlfcn.h>
#import <string.h>

// ---------------------------------------------------------------- api surface
typedef struct {
    void *(*domain_get)(void);
    void *(*domain_get_assemblies)(void *domain, size_t *count);
    void *(*assembly_get_image)(void *assembly);
    void *(*class_from_name)(void *image, const char *ns, const char *name);
    void *(*class_get_method_from_name)(void *klass, const char *name, int argc);
    void *(*class_get_fields)(void *klass, void **iter);
    void *(*class_get_name)(void *klass);
    const char *(*field_get_name)(void *field);
    size_t (*field_get_offset)(void *field);
    void (*field_static_get_value)(void *field, void *out);
    const char *(*image_get_name)(void *image);
    void *(*method_get_pointer)(void *method);
} PHIl2Cpp;

static PHIl2Cpp g_ic;
static int g_ready = 0;

// ---------------------------------------------------------------- symbol lookup
static void *symtab_lookup(const char *name) {
    const struct mach_header_64 *hdr = (const struct mach_header_64 *)_dyld_get_image_header(0);
    if (!hdr || hdr->magic != MH_MAGIC_64) return NULL;
    intptr_t slide = _dyld_get_image_vmaddr_slide(0);

    const struct symtab_command *sym = NULL;
    const struct load_command *lc = (const struct load_command *)(hdr + 1);
    for (uint32_t i = 0; i < hdr->ncmds; i++) {
        if (lc->cmd == LC_SYMTAB) { sym = (const struct symtab_command *)lc; break; }
        lc = (const struct load_command *)((const uint8_t *)lc + lc->cmdsize);
    }
    if (!sym) return NULL;

    const struct nlist_64 *syms = (const struct nlist_64 *)((const uint8_t *)hdr + sym->symoff);
    const char *strs = (const char *)hdr + sym->stroff;

    for (uint32_t i = 0; i < sym->nsyms; i++) {
        const struct nlist_64 *nl = &syms[i];
        if (nl->n_un.n_strx == 0 || !(nl->n_type & N_SECT)) continue;
        const char *s = strs + nl->n_un.n_strx;
        // C symbols carry a leading underscore in the string table
        if (s[0] == '_' && strcmp(s + 1, name) == 0) return (void *)(slide + nl->n_value);
    }
    return NULL;
}

void *PHIL2CPP(const char *sym) {
    void *p = dlsym(RTLD_DEFAULT, sym);
    if (p) return p;
    return symtab_lookup(sym);
}

#define RESOLVE(field, name)                                   \
    do {                                                       \
        void *p = PHIL2CPP(name);                              \
        if (!p) { missing = name; goto fail; }                 \
        *(void **)(&g_ic.field) = p;                           \
    } while (0)

int PHIL2CPPReady(void) {
    static dispatch_once_t once;
    static const char *missing = NULL;
    dispatch_once(&once, ^{
        RESOLVE(domain_get, "il2cpp_domain_get");
        RESOLVE(domain_get_assemblies, "il2cpp_domain_get_assemblies");
        RESOLVE(assembly_get_image, "il2cpp_assembly_get_image");
        RESOLVE(class_from_name, "il2cpp_class_from_name");
        RESOLVE(class_get_method_from_name, "il2cpp_class_get_method_from_name");
        RESOLVE(class_get_fields, "il2cpp_class_get_fields");
        RESOLVE(class_get_name, "il2cpp_class_get_name");
        RESOLVE(field_get_name, "il2cpp_field_get_name");
        RESOLVE(field_get_offset, "il2cpp_field_get_offset");
        RESOLVE(field_static_get_value, "il2cpp_field_static_get_value");
        RESOLVE(image_get_name, "il2cpp_image_get_name");
        // not fatal: fall back to reading methodPointer from the MethodInfo head
        g_ic.method_get_pointer = (void *(*)(void *))PHIL2CPP("il2cpp_method_get_pointer");
        g_ready = 1;
        return;
fail:
        g_ready = 0;
        NSLog(@"[phantom] il2cpp symbol missing: %s", missing);
    });
    return g_ready;
}

// ---------------------------------------------------------------- helpers
void *ph_image_named(const char *name) {
    if (!PHIL2CPPReady()) return NULL;
    size_t n = 0;
    void **asm_ = (void **)g_ic.domain_get_assemblies(g_ic.domain_get(), &n);
    if (!asm_) return NULL;
    for (size_t i = 0; i < n; i++) {
        void *img = g_ic.assembly_get_image(asm_[i]);
        const char *in = img ? g_ic.image_get_name(img) : NULL;
        if (in && strcmp(in, name) == 0) return img;
    }
    return NULL;
}

void *ph_class(const char *image, const char *ns, const char *name) {
    void *img = ph_image_named(image);
    if (!img) return NULL;
    return g_ic.class_from_name(img, ns, name);
}

// cached field offset lookup -- field offsets move between builds, names do not
size_t ph_field_offset(void *klass, const char *name) {
    if (!klass || !PHIL2CPPReady()) return 0;
    void *iter = NULL;
    void *f;
    while ((f = g_ic.class_get_fields(klass, &iter))) {
        const char *fn = g_ic.field_get_name(f);
        if (fn && strcmp(fn, name) == 0) return g_ic.field_get_offset(f);
    }
    return 0;
}

void *ph_field(void *klass, const char *name) {    if (!klass || !PHIL2CPPReady()) return NULL;
    void *iter = NULL;
    void *f;
    while ((f = g_ic.class_get_fields(klass, &iter))) {
        const char *fn = g_ic.field_get_name(f);
        if (fn && strcmp(fn, name) == 0) return f;
    }
    return NULL;
}

// compiled method pointer: instance methods are (self, args..., MethodInfo*)
void *ph_method(void *klass, const char *name, int argc) {
    if (!klass || !PHIL2CPPReady()) return NULL;
    void *m = g_ic.class_get_method_from_name(klass, name, argc);
    if (!m) return NULL;
    if (g_ic.method_get_pointer) return g_ic.method_get_pointer(m);
    return *(void **)m;                    // MethodInfo::methodPointer is the first field
}

// ---------------------------------------------------------------- managed layout
// 64-bit il2cpp: object header is 0x10, array length at 0x18, elements at 0x20.
// List<T> boxes _items (array) + _size.
#define PH_OBJ_HEADER   0x10
#define PH_ARRAY_LEN(p) (*(int32_t *)((uint8_t *)(p) + 0x18))
#define PH_ARRAY_DATA(p) ((uint8_t *)(p) + 0x20)
#define PH_STR_CHARS(p) ((uint16_t *)((uint8_t *)(p) + 0x14))

int32_t ph_array_len(void *arr) {
    if (!arr) return 0;
    int32_t n = PH_ARRAY_LEN(arr);
    return (n > 0 && n < 1 << 20) ? n : 0;
}

void *ph_array_at(void *arr, int32_t i) {
    if (!arr || i < 0 || i >= ph_array_len(arr)) return NULL;
    return *(void **)(PH_ARRAY_DATA(arr) + (size_t)i * 8);
}

// static field read: caller passes an 8-byte out slot for a reference type
void ph_field_static_read(void *field, void *out) {
    if (!field || !PHIL2CPPReady() || !g_ic.field_static_get_value) {
        *(void **)out = NULL;
        return;
    }
    g_ic.field_static_get_value(field, out);
}
