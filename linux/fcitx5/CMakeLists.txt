# Fcitx5 addon for Taipo (distro build). Needs libfcitx5core-dev and a built libtaipo_core.a:
#   (cd ../rust && cargo build --release)
#   cmake -B build -DCMAKE_INSTALL_PREFIX=/usr && cmake --build build && ctest --test-dir build
# Hosts without CMake: build.sh does the same with g++.
cmake_minimum_required(VERSION 3.16)
project(fcitx5-taipo VERSION 0.2.0 LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)

find_package(Fcitx5Core 5.0 REQUIRED)
find_package(Threads REQUIRED)

set(TAIPO_CORE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../rust/target/release" CACHE PATH "Directory with libtaipo_core.a")
set(TAIPO_ROOT_DEFAULT "/usr/lib/taipo" CACHE STRING "Taipo install root (data/zh.tsv, models/k2t-v42-*.tpk)")

add_library(taipo_core STATIC IMPORTED)
set_target_properties(taipo_core PROPERTIES
  IMPORTED_LOCATION "${TAIPO_CORE_DIR}/libtaipo_core.a"
  INTERFACE_INCLUDE_DIRECTORIES "${CMAKE_CURRENT_SOURCE_DIR}/../rust/taipo-core/include"
  INTERFACE_LINK_LIBRARIES "Threads::Threads;${CMAKE_DL_LIBS};m")

add_library(fcitx5-taipo MODULE src/taipo.cpp src/session.cpp)
set_target_properties(fcitx5-taipo PROPERTIES PREFIX "")
target_compile_options(fcitx5-taipo PRIVATE -Wall -Wextra)
target_compile_definitions(fcitx5-taipo PRIVATE TAIPO_ROOT_DEFAULT="${TAIPO_ROOT_DEFAULT}")
target_link_libraries(fcitx5-taipo PRIVATE Fcitx5::Core taipo_core)
# The Rust core is linked in statically; keep its symbols out of the fcitx5 process namespace.
target_link_options(fcitx5-taipo PRIVATE "LINKER:--exclude-libs,ALL" "LINKER:--no-undefined")

install(TARGETS fcitx5-taipo DESTINATION "${FCITX_INSTALL_ADDONDIR}")
install(FILES taipo-addon.conf RENAME taipo.conf DESTINATION "${FCITX_INSTALL_PKGDATADIR}/addon")
install(FILES taipo.conf DESTINATION "${FCITX_INSTALL_PKGDATADIR}/inputmethod")

enable_testing()
add_executable(test_session tests/test_session.cpp src/session.cpp)
target_include_directories(test_session PRIVATE src)
target_link_libraries(test_session PRIVATE Fcitx5::Utils taipo_core)
add_test(NAME test_session COMMAND test_session)
