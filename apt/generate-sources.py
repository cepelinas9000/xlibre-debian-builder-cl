#!/usr/bin/env python3

"""
Script to debian apt.sources
"""

APIS=["modern","v470","v340"]

XVERSIONS=["master","release-25.2","release-25.1"]

DISTRIBS = {
 'ubuntu' : ['resolute','stonking','noble'],
 'debian' : ['bookworm','forky','trixie'],
 'devuan' : ['daedalus','excalibur','freia'],

}



TEMPLATE="""Types: deb
URIs: file:/@ABS_PATH_TO_HERE@
Suites: @SUITE@
Components: @XVERSION@/@API@
Signed-By: /@ABS_PATH_TO_HERE@/cepelinas9000-distros-signing-key.asc
"""


for distrib, suites in DISTRIBS.items():
    for s in suites:
        for xversion in XVERSIONS:
            for api in APIS:
                t = TEMPLATE.replace("@SUITE@",s)
                t = t.replace("@XVERSION@",xversion)
                t = t.replace("@API@",api)
                print(t)

