cmake_minimum_required(VERSION 3.16)

set(OTA_VERSION "1.0.0+1" CACHE STRING "SemVer plus increasing OTA build number")
set(PROJECT_VER "${OTA_VERSION}")
include($ENV{IDF_PATH}/tools/cmake/project.cmake)
project(otakulink_JC4827W543_v1)
