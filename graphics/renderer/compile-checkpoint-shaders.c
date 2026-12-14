/* Small Win32 fixture compiler. Use the same D3DCompile export as FXC. */
#define API __declspec(dllimport) __stdcall
#define GENERIC_READ 0x80000000u
#define GENERIC_WRITE 0x40000000u
#define OPEN_EXISTING 3u
#define CREATE_ALWAYS 2u

typedef struct Blob Blob;
struct BlobVTable {
    void *QueryInterface;
    void *AddRef;
    unsigned (__stdcall *Release)(Blob *);
    void *(__stdcall *GetBufferPointer)(Blob *);
    unsigned (__stdcall *GetBufferSize)(Blob *);
};
struct Blob { const struct BlobVTable *vt; };

API void * CreateFileA(const char *, unsigned, unsigned, void *, unsigned, unsigned, void *);
API int ReadFile(void *, void *, unsigned, unsigned *, void *);
API int WriteFile(void *, const void *, unsigned, unsigned *, void *);
API int CloseHandle(void *);
API void ExitProcess(unsigned);
API long D3DCompile(const void *, unsigned, const char *, void *, void *, const char *,
                    const char *, unsigned, unsigned, Blob **, Blob **);

static char source[4096];
static unsigned size;

static void compile(const char *entry, const char *profile, const char *path)
{
    Blob *blob = 0;
    if (D3DCompile(source, size, 0, 0, 0, entry, profile, 1u << 15, 0, &blob, 0) < 0)
        ExitProcess(3);
    void *file = CreateFileA(path, GENERIC_WRITE, 0, 0, CREATE_ALWAYS, 0, 0);
    unsigned written = 0;
    unsigned expected = blob->vt->GetBufferSize(blob);
    if (file == (void *)-1 || !WriteFile(file, blob->vt->GetBufferPointer(blob), expected, &written, 0) ||
        written != expected || !CloseHandle(file))
        ExitProcess(4);
    blob->vt->Release(blob);
}

void entry(void)
{
    void *file = CreateFileA("checkpoint-draw.hlsl", GENERIC_READ, 1, 0, OPEN_EXISTING, 0, 0);
    if (file == (void *)-1 || !ReadFile(file, source, sizeof(source), &size, 0) ||
        size == 0 || size == sizeof(source) || !CloseHandle(file))
        ExitProcess(2);
    compile("vertex_main", "vs_5_0", "checkpoint-vs.dxbc");
    compile("pixel_main", "ps_5_0", "checkpoint-ps.dxbc");
    ExitProcess(0);
}
