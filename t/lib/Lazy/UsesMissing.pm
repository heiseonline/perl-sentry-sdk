package Lazy::UsesMissing;

# Fails to compile: what it uses is not installed
use Does::Not::Exist;
1;
