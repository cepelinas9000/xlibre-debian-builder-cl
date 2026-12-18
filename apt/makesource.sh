#!/bin/bash

echo "This script generates debian sources file"

TEMPLATE="apt-source.template"

distname=`lsb_release -si | awk '{print tolower($0)}'` 

codename=`lsb_release -sc | awk '{print tolower($0)}'`

current_path=`realpath .`

declare -a version=( "master" "release-25.2" "release-25.1" )
declare -a flavor=( "modern" "v470" "v340" )

for v in "${version[@]}"; do

  for f in "${flavor[@]}";do

   p="$codename/$v/$f"
   
   filetmpl="xlibre-$distname-$codename-$v-$f-repo.sources"

   #echo $filetmpl
   if [ -d "dists/$p" ]; then
     cp $TEMPLATE $filetmpl
     sed -n -e s/@ABS_PATH_HERE@/"${current_path//\//\\/}"/  -e s/@SUITE@/$codename/  -e s/@BRANCH@/$v/ -e s/@SDKFLAVOR@/$f/ -e p -i $filetmpl
   else
     echo "$p - not found, skipping"
   fi
  done

done