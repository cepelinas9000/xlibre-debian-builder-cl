#!/bin/bash

# devuan have nosystemd

PROFILES=modern BACKPORTS=1 BUILD_PROFILES=nosystemd ./03-build-all.sh
