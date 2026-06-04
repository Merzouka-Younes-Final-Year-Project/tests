#!/bin/bash

> ./states.log
turbostat -i 2 --enable Time_Of_Day_Seconds | tee states.log
