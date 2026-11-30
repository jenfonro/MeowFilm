{
  "target_defaults": {
    "defines": ["NAPI_VERSION=8"],
    "cflags": ["-O2", "-fPIC", "-fvisibility=hidden"],
    "cflags_cc": ["-std=c++17"],
    "conditions": [
      ["OS=='win'", {
        "defines": ["WIN32_LEAN_AND_MEAN", "NOMINMAX"],
        "msvs_settings": {
          "VCCLCompilerTool": {
            "ExceptionHandling": 1,
            "AdditionalOptions!": ["-std:c++20"],
            "LanguageStandard": "stdcpp17",
            "AdditionalOptions": ["/utf-8"]
          }
        }
      }],
      ["OS=='mac'", {
        "xcode_settings": {
          "CLANG_CXX_LANGUAGE_STANDARD": "c++17",
          "GCC_ENABLE_CPP_EXCEPTIONS": "YES",
          "GCC_SYMBOLS_PRIVATE_EXTERN": "YES"
        }
      }]
    ]
  },
  "targets": [
    {
      "target_name": "storage_native",
      "sources": ["native/addon.cc", "native/storage-lock.cc"],
      "cflags_cc!": ["-fno-exceptions", "-fno-rtti"],
      "conditions": [
        ["OS=='linux'", {
          "libraries": ["-lpthread"],
          "ldflags": ["-Wl,-Bsymbolic", "-Wl,--exclude-libs,ALL"]
        }],
        ["OS=='win'", { "defines!": ["_HAS_EXCEPTIONS=0"] }]
      ]
    }
  ]
}
