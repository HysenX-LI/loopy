cmake_minimum_required(VERSION 3.5.0)
project(llm)

set(CMAKE_CXX_STANDARD 17)

# AKI 源码依赖 (git clone 到 aki/ 子目录)
# PRODUCTION TODO: 确保 aki/ 目录存在, 或改用 ohpm har 包依赖
add_subdirectory(aki)
target_link_libraries(llm PUBLIC aki_jsbind)

# PRODUCTION TODO: 链接你的 LLM 引擎库
# target_link_libraries(llm PUBLIC your_llm_engine)

add_library(llm SHARED llm_bridge.cpp)
