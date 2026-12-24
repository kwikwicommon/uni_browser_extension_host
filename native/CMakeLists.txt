cmake_minimum_required(VERSION 3.16)
project(uni_browser_extension_native_host LANGUAGES CXX)

set(LOCAL_APP_BRIDGE_APP_ID "localapp" CACHE STRING "Application ID baked into the native messaging host")
set(LOCAL_APP_BRIDGE_NATIVE_HOST_NAME "native-host" CACHE STRING "Output executable target name")

add_executable(${LOCAL_APP_BRIDGE_NATIVE_HOST_NAME}
  "${CMAKE_CURRENT_LIST_DIR}/native_host.cpp"
)

target_compile_features(${LOCAL_APP_BRIDGE_NATIVE_HOST_NAME} PRIVATE cxx_std_17)
set_target_properties(${LOCAL_APP_BRIDGE_NATIVE_HOST_NAME} PROPERTIES
  CXX_STANDARD 17
  CXX_STANDARD_REQUIRED ON
  CXX_EXTENSIONS OFF
)

target_compile_definitions(${LOCAL_APP_BRIDGE_NATIVE_HOST_NAME} PRIVATE
  LOCAL_APP_BRIDGE_APP_ID="${LOCAL_APP_BRIDGE_APP_ID}"
)

if(WIN32)
  target_compile_definitions(${LOCAL_APP_BRIDGE_NATIVE_HOST_NAME} PRIVATE
    UNICODE
    _UNICODE
  )
  target_link_libraries(${LOCAL_APP_BRIDGE_NATIVE_HOST_NAME} PRIVATE ws2_32 advapi32)
else()
  find_package(Threads REQUIRED)
  target_link_libraries(${LOCAL_APP_BRIDGE_NATIVE_HOST_NAME} PRIVATE Threads::Threads)
endif()
