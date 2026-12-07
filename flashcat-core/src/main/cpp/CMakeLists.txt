cmake_minimum_required(VERSION 3.5.0)
project(flashcat_storage C)

# Pure C: no C++ runtime is linked into the host app.
add_library(flashcat_storage SHARED segment_store.c napi_init.c)
set_property(TARGET flashcat_storage PROPERTY C_STANDARD 11)
# Nothing is exported: the N-API module registers itself from a constructor.
target_compile_options(flashcat_storage PRIVATE -O2 -Wall -Wextra -fvisibility=hidden)
target_link_libraries(flashcat_storage PUBLIC libace_napi.z.so)
