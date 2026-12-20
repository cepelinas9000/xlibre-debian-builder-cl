#!/bin/bash

echo "This script generates debian sources files"

TEMPLATE="apt-source.template"

# or enter manually, distname=ubuntu codename=resolute

distname=`lsb_release -si | awk '{print tolower($0)}'` 
codename=`lsb_release -sc | awk '{print tolower($0)}'`

realcodename="$codename"
if [ "A$distname" == "Alinuxmint" ]; then

   if [ "A$codename" = "Aadrien" ]; then
      realcodename="resolute"
   fi
   echo "Running on linuxmint,  changing code name $realcodename"
fi

current_path=`realpath .`

declare -a version=( "master" "release-25.2" "release-25.1" )
declare -a flavor=( "modern" "v470" "v340" )

for v in "${version[@]}"; do

  for f in "${flavor[@]}";do

   p="$realcodename/$v/$f"
   
   filetmpl="xlibre-$distname-$codename-$v-$f-repo.sources"

   #echo $filetmpl
   if [ -d "dists/$p" ]; then
     cp $TEMPLATE $filetmpl
     sed -n -e s/@ABS_PATH_HERE@/"${current_path//\//\\/}"/  -e s/@SUITE@/$realcodename/  -e s/@BRANCH@/$v/ -e s/@SDKFLAVOR@/$f/ -e p -i $filetmpl
     echo "$filetmpl" generated
   else
     echo "$p - not found, skipping"
   fi
  done

done
