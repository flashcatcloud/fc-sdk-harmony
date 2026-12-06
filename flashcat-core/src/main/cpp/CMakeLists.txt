cmake_minimum_required(VERSION 3.5.0)
project(flashcat_storage C)

# Pure C: no C++ runtime is linked into the host app.
add_library(flashcat_storage SHARED segment_store.c napi_init.c)
set_property(TARGET flashcat_storage PROPERTY C_STANDARD 11)
target_compile_options(flashcat_storage PRIVATE -O2 -Wall -Wextra)
target_link_libraries(flashcat_storage PUBLIC libace_napi.z.so)
