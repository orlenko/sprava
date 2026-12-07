# Keep contributor credits and mentions in titles. Only shorten the maintainer's generated PR byline.
/^\* /s| by @orlenko in (https://github\.com/orlenko/sprava/pull/[0-9]+)([[:space:]]*)$| \1\2|
