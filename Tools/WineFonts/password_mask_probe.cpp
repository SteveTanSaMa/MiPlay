#include <windows.h>
#include <dwrite_2.h>
#include <cstdio>
#include <cstring>
#include <cwchar>

class MaskSource final : public IDWriteTextAnalysisSource {
public:
    explicit MaskSource(wchar_t value) : character(value) {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void **object) override {
        if (!object) return E_POINTER;
        *object = nullptr;
        if (iid != __uuidof(IUnknown) && iid != __uuidof(IDWriteTextAnalysisSource))
            return E_NOINTERFACE;
        *object = static_cast<IDWriteTextAnalysisSource *>(this);
        AddRef();
        return S_OK;
    }

    ULONG STDMETHODCALLTYPE AddRef() override { return ++references; }
    ULONG STDMETHODCALLTYPE Release() override { return --references; }

    HRESULT STDMETHODCALLTYPE GetTextAtPosition(UINT32 position, const wchar_t **text, UINT32 *length) override {
        *text = position == 0 ? &character : nullptr;
        *length = position == 0 ? 1 : 0;
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE GetTextBeforePosition(UINT32 position, const wchar_t **text, UINT32 *length) override {
        *text = position == 1 ? &character : nullptr;
        *length = position == 1 ? 1 : 0;
        return S_OK;
    }

    DWRITE_READING_DIRECTION STDMETHODCALLTYPE GetParagraphReadingDirection() override {
        return DWRITE_READING_DIRECTION_LEFT_TO_RIGHT;
    }

    HRESULT STDMETHODCALLTYPE GetLocaleName(UINT32 position, UINT32 *length, const wchar_t **locale) override {
        *length = position == 0 ? 1 : 0;
        *locale = L"zh-CN";
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE GetNumberSubstitution(
        UINT32 position, UINT32 *length, IDWriteNumberSubstitution **substitution
    ) override {
        *length = position == 0 ? 1 : 0;
        *substitution = nullptr;
        return S_OK;
    }

private:
    const wchar_t character;
    ULONG references = 1;
};

static bool map(IDWriteFontFallback *fallback, UINT32 codepoint, const wchar_t *base, const wchar_t *expected) {
    MaskSource source(static_cast<wchar_t>(codepoint));
    IDWriteFont *font = nullptr;
    UINT32 length = 0;
    float scale = 0.0f;
    const HRESULT result = fallback->MapCharacters(
        &source, 0, 1, nullptr, base, DWRITE_FONT_WEIGHT_NORMAL,
        DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, &length, &font, &scale
    );
    wchar_t name[128] = {};
    UINT16 glyph = 0;
    if (SUCCEEDED(result) && font) {
        IDWriteFontFamily *family = nullptr;
        if (SUCCEEDED(font->GetFontFamily(&family))) {
            IDWriteLocalizedStrings *names = nullptr;
            if (SUCCEEDED(family->GetFamilyNames(&names))) {
                UINT32 index = 0;
                BOOL hasEnglish = FALSE;
                if (FAILED(names->FindLocaleName(L"en-us", &index, &hasEnglish)) || !hasEnglish) index = 0;
                names->GetString(index, name, static_cast<UINT32>(sizeof(name) / sizeof(name[0])));
                names->Release();
            }
            family->Release();
        }
        IDWriteFontFace *face = nullptr;
        if (SUCCEEDED(font->CreateFontFace(&face))) {
            face->GetGlyphIndices(&codepoint, 1, &glyph);
            face->Release();
        }
    }
    const bool matches = SUCCEEDED(result) && length == 1
        && (expected ? font && glyph && std::wcscmp(name, expected) == 0 : !font);
    std::printf("U+%04lX base=%ls family=%ls glyph=%u %s\n",
                static_cast<unsigned long>(codepoint), base, font ? name : L"(none)", glyph,
                matches ? "PASS" : "FAIL");
    if (font) font->Release();
    return matches;
}

int main(int argc, char **argv) {
    if (argc != 2 || (std::strcmp(argv[1], "stock") != 0 && std::strcmp(argv[1], "patched") != 0)) return 2;
    const bool patched = std::strcmp(argv[1], "patched") == 0;
    IDWriteFactory2 *factory = nullptr;
    if (FAILED(DWriteCreateFactory(
            DWRITE_FACTORY_TYPE_ISOLATED, __uuidof(IDWriteFactory2), reinterpret_cast<IUnknown **>(&factory)
        ))) return 3;
    IDWriteFontFallback *fallback = nullptr;
    const HRESULT result = factory->GetSystemFontFallback(&fallback);
    if (FAILED(result)) {
        factory->Release();
        return 4;
    }
    bool passed = true;
    const UINT32 masks[] = {0x2022, 0x25a0, 0x25cf, 0x25e6};
    for (const UINT32 codepoint : masks)
        passed = map(fallback, codepoint, L"Marlett", patched ? L"Source Han Sans CN" : nullptr) && passed;
    // Existing coverage takes priority, and the adjacent white circle stays unmapped.
    passed = map(fallback, 0x2022, L"Tahoma", L"Tahoma") && passed;
    passed = map(fallback, 0x25cb, L"Marlett", nullptr) && passed;
    fallback->Release();
    factory->Release();
    return passed ? 0 : 1;
}
