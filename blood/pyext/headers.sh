#!/bin/sh
# Copies what pyext's C sources include from src and tests into the package.
cd "$(dirname "$0")" && rm -rf include ext && cp -r ../../src/python/capi/include include &&
  cp ../../src/python/capi/helpers.py ../../src/python/capi/c/typeslots.inc include/ && cp -r ../../tests/python/capi/ext/_capi_test ext
