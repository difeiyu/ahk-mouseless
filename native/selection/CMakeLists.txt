cmake_minimum_required(VERSION 3.24)
project(NativeSelectionCore VERSION 0.2.0 LANGUAGES CXX)
if(NOT WIN32)
  message(FATAL_ERROR "NativeSelectionCore is Windows-only.")
endif()
add_library(NativeSelectionCore SHARED src/NativeSelectionCore.cpp)
target_compile_features(NativeSelectionCore PUBLIC cxx_std_20)
target_compile_definitions(NativeSelectionCore PRIVATE UNICODE _UNICODE WIN32_LEAN_AND_MEAN NOMINMAX NSCORE_EXPORTS)
target_include_directories(NativeSelectionCore PUBLIC include)
target_link_libraries(NativeSelectionCore PRIVATE user32)
set_target_properties(NativeSelectionCore PROPERTIES
  OUTPUT_NAME "NativeSelectionCore"
  RUNTIME_OUTPUT_DIRECTORY "\${CMAKE_CURRENT_SOURCE_DIR}/bin"
  LIBRARY_OUTPUT_DIRECTORY "\${CMAKE_CURRENT_SOURCE_DIR}/bin"
)
foreach(config DEBUG RELEASE RELWITHDEBINFO MINSIZEREL)
  set_target_properties(NativeSelectionCore PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY_\${config} "\${CMAKE_CURRENT_SOURCE_DIR}/bin"
    LIBRARY_OUTPUT_DIRECTORY_\${config} "\${CMAKE_CURRENT_SOURCE_DIR}/bin"
  )
endforeach()
if(MSVC)
  target_compile_options(NativeSelectionCore PRIVATE /W4 /permissive- /EHsc /utf-8)
endif()
