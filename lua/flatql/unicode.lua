-- Unicode's general categories, blocks and case mappings, for regular expressions (regex.lua),
-- upper() and lower(), which load it when they need it. scripts/unicode.lua writes the data in the
-- strings below from the Unicode Character Database, pinned in scripts/pins.sh; the code is
-- edited here. Each table is made from its string at its first use.
--
-- The data is Unicode's, under this license:
--
-- UNICODE LICENSE V3
--
-- COPYRIGHT AND PERMISSION NOTICE
--
-- Copyright © 1991-2026 Unicode, Inc.
--
-- NOTICE TO USER: Carefully read the following legal agreement. BY
-- DOWNLOADING, INSTALLING, COPYING OR OTHERWISE USING DATA FILES, AND/OR
-- SOFTWARE, YOU UNEQUIVOCALLY ACCEPT, AND AGREE TO BE BOUND BY, ALL OF THE
-- TERMS AND CONDITIONS OF THIS AGREEMENT. IF YOU DO NOT AGREE, DO NOT
-- DOWNLOAD, INSTALL, COPY, DISTRIBUTE OR USE THE DATA FILES OR SOFTWARE.
--
-- Permission is hereby granted, free of charge, to any person obtaining a
-- copy of data files and any associated documentation (the "Data Files") or
-- software and any associated documentation (the "Software") to deal in the
-- Data Files or Software without restriction, including without limitation
-- the rights to use, copy, modify, merge, publish, distribute, and/or sell
-- copies of the Data Files or Software, and to permit persons to whom the
-- Data Files or Software are furnished to do so, provided that either (a)
-- this copyright and permission notice appear with all copies of the Data
-- Files or Software, or (b) this copyright and permission notice appear in
-- associated Documentation.
--
-- THE DATA FILES AND SOFTWARE ARE PROVIDED "AS IS", WITHOUT WARRANTY OF ANY
-- KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
-- MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT OF
-- THIRD PARTY RIGHTS.
--
-- IN NO EVENT SHALL THE COPYRIGHT HOLDER OR HOLDERS INCLUDED IN THIS NOTICE
-- BE LIABLE FOR ANY CLAIM, OR ANY SPECIAL INDIRECT OR CONSEQUENTIAL DAMAGES,
-- OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS,
-- WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION,
-- ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THE DATA
-- FILES OR SOFTWARE.
--
-- Except as contained in this notice, the name of a copyright holder shall
-- not be used in advertising or otherwise to promote the sale, use or other
-- dealings in these Data Files or Software without prior written
-- authorization of the copyright holder.
local U8 = require("flatql.utf8util")

local M = {}

M.VERSION = "17.0.0"

-- The full case mappings that are more than one character: from=to+to (hexadecimal).
local UPPER_SPECIAL = [[
df=53+53 fb00=46+46 fb01=46+49 fb02=46+4c fb03=46+46+49 fb04=46+46+4c fb05=53+54 fb06=53+54
587=535+552 fb13=544+546 fb14=544+535 fb15=544+53b fb16=54e+546 fb17=544+53d 149=2bc+4e
390=399+308+301 3b0=3a5+308+301 1f0=4a+30c 1e96=48+331 1e97=54+308 1e98=57+30a 1e99=59+30a
1e9a=41+2be 1f50=3a5+313 1f52=3a5+313+300 1f54=3a5+313+301 1f56=3a5+313+342 1fb6=391+342
1fc6=397+342 1fd2=399+308+300 1fd3=399+308+301 1fd6=399+342 1fd7=399+308+342 1fe2=3a5+308+300
1fe3=3a5+308+301 1fe4=3a1+313 1fe6=3a5+342 1fe7=3a5+308+342 1ff6=3a9+342 1f80=1f08+399
1f81=1f09+399 1f82=1f0a+399 1f83=1f0b+399 1f84=1f0c+399 1f85=1f0d+399 1f86=1f0e+399
1f87=1f0f+399 1f88=1f08+399 1f89=1f09+399 1f8a=1f0a+399 1f8b=1f0b+399 1f8c=1f0c+399
1f8d=1f0d+399 1f8e=1f0e+399 1f8f=1f0f+399 1f90=1f28+399 1f91=1f29+399 1f92=1f2a+399
1f93=1f2b+399 1f94=1f2c+399 1f95=1f2d+399 1f96=1f2e+399 1f97=1f2f+399 1f98=1f28+399
1f99=1f29+399 1f9a=1f2a+399 1f9b=1f2b+399 1f9c=1f2c+399 1f9d=1f2d+399 1f9e=1f2e+399
1f9f=1f2f+399 1fa0=1f68+399 1fa1=1f69+399 1fa2=1f6a+399 1fa3=1f6b+399 1fa4=1f6c+399
1fa5=1f6d+399 1fa6=1f6e+399 1fa7=1f6f+399 1fa8=1f68+399 1fa9=1f69+399 1faa=1f6a+399
1fab=1f6b+399 1fac=1f6c+399 1fad=1f6d+399 1fae=1f6e+399 1faf=1f6f+399 1fb3=391+399 1fbc=391+399
1fc3=397+399 1fcc=397+399 1ff3=3a9+399 1ffc=3a9+399 1fb2=1fba+399 1fb4=386+399 1fc2=1fca+399
1fc4=389+399 1ff2=1ffa+399 1ff4=38f+399 1fb7=391+342+399 1fc7=397+342+399 1ff7=3a9+342+399
]]
local LOWER_SPECIAL = [[
130=69+307 1f88=1f80 1f89=1f81 1f8a=1f82 1f8b=1f83 1f8c=1f84 1f8d=1f85 1f8e=1f86 1f8f=1f87
1f98=1f90 1f99=1f91 1f9a=1f92 1f9b=1f93 1f9c=1f94 1f9d=1f95 1f9e=1f96 1f9f=1f97 1fa8=1fa0
1fa9=1fa1 1faa=1fa2 1fab=1fa3 1fac=1fa4 1fad=1fa5 1fae=1fa6 1faf=1fa7 1fbc=1fb3 1fcc=1fc3
1ffc=1ff3
]]

-- The Cased characters besides Lu, Ll and Lt, and the Case_Ignorable ones besides Mn, Me, Cf,
-- Lm and Sk (hexadecimal).
local CASED = [[
aa ba 2b0-2b8 2c0-2c1 2e0-2e4 345 37a 10fc 1d2c-1d6a 1d78 1d9b-1dbf 2071 207f 2090-209c
2160-217f 24b6-24e9 2c7c-2c7d a69c-a69d a770 a7f1-a7f4 a7f8-a7f9 ab5c-ab5f ab69 10780
10783-10785 10787-107b0 107b2-107ba 1e030-1e06d 1f130-1f149 1f150-1f169 1f170-1f189
]]
local IGNORABLE = [[
27 2e 3a b7 387 55f 5f4 2018-2019 2024 2027 fe13 fe52 fe55 ff07 ff0e ff1a
]]

-- The categories' names, as CATEGORIES' letters A, B, ... name them.
local NAMES = [[
Cc Zs Po Sc Ps Pe Sm Pd Nd Lu Sk Pc Ll So Lo Pi Cf No Pf Lt Lm Mn Cn Me Mc Nl Zl Zp Cs Co
]]
-- The categories in runs from U+0000: a letter, and how many characters (none: one).
local CATEGORIES = [[
A32BC3DC3EFCGCHC2I10C2G3C2J26ECFKLKM26EGFGA33BCD4NCKNOPGQNKNGR2KMC2KROSR3CJ23GJ7M24GM8JMJMJMJMJM
JMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJM2JMJMJMJMJMJMJMJM2JMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJM
JMJMJMJMJMJMJMJ2MJMJM3J2MJMJ2MJ3M2J4MJ2MJ3M3J2MJ2MJMJMJ2MJM2JMJ2MJ3MJMJ2M2OJM3O4JTMJTMJTMJMJMJMJ
MJMJMJMJM2JMJMJMJMJMJMJMJMJM2JTMJMJ3MJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJM7
J2MJ2M2JMJ4MJMJMJMJM69O2M26U18K4U12K14U5K7UKUK17V112JMJMUKJMW2UM3CJW4K2JCJ3WJWJ2MJ17WJ9M35JM2J3
M3JMJMJMJMJMJMJMJMJMJMJMJM5JMGJMJ2M2J51M48JMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMNV5X2JMJMJMJMJMJMJMJ
MJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJ2MJMJMJMJMJMJM2JMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJ
MJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMWJ38W2UC6M41CHW2N2DWV45HVCV2CV2CVW8O27W4
O4C2W11Q6G3C2DC2N2V11CQC3O32UO10V21I10C4O2VO99COV7QNV6U2V2NV4O2I10O3N2OC14WQOVO30V27W2O89V11OW14
I10O33V9U2NC3UW2VD2O22V4UV9UV3UV5W2C15WO25V3W2CWO11W5O24KO7Q2W5V9O41UV24QV32YO54VYVOY3V8Y4VY2OV7
O10V2C2I10CUO15VY2WO8W2O2W2O22WO7WOW3O4W2VOY3V4W2Y2W2Y2VOW8YW4O2WO3V2W2I10O2D2R6NDOCVW2V2YWO6W4
O2W2O22WO7WO2WO2WO2W2VWY3V2W4V2W2V3W3VW7O4WOW7I10V2O3VCW10V2YWO9WO3WO22WO7WO2WO5W2VOY3V5WV2YWY2V
W2OW15O2V2W2I10CDW7OV6WVY2WO8W2O2W2O22WO7WO2WO5W2VOYVYV4W2Y2W2Y2VW7V2YW4O2WO3V2W2I10NOR6W10VOWO6
W3O3WO4W3O2WOWO2W3O2W3O3W3O12W4Y2VY2W3Y3WY3VW2OW6YW14I10R3N6DNW5VY3VO8WO3WO23WO16W2VOV3Y4WV3WV4
W7V2WO3WO2W2O2V2W2I10W7CR7NOVY2CO8WO3WO23WO10WO5W2VOYVY5WVY2WY2V2W7Y2W5O3WO2V2W2I10WO2YW12V2Y2O9
WO3WO41V2OY3V4WY3WY3VONW4O3YR7O3V2W2I10R9NO6WVY2WO18W3O24WO9WOW2O7W3VW4Y3V3WVWY8W6I10W2Y2CW12O48
VO2V7W4DO6UV8CI10C2W37O2WOWO5WO24WOWO10VO2V9OW2O5WUWV7WI10W2O4W32ON3C15NCN3V2N6I10R10NVNVNVEFEF
Y2O8WO36W4V14YV5CV2O5V11WV36WN8VN6WN2C5N4C2W37O43Y2V4YV6YV2Y2V2OI10C6O6Y2V2O4V3OY3O2Y7O3V4O13VY2
V2Y6VOYI10Y3VN2J38WJW5JW2M43CUM3O329WO4W2O7WOWO4W2O41WO4W2O33WO4W2O7WOWO4W2O15WO57WO4W2O67W2V3C9
R20W3O16N10W6J86W2M6W2HO620NCO17BO26EFW3O75C3Z3O8W7O18V3YW9O19V2YC2W9O18V2W12O13WO3WV2W12O52V2Y
V7Y8VY2V11C3UC3DOVW2I10W6R10W6C6HC4V3QVI10W6O35UO53W7O5V2O34VOW5O70W10O31WV3Y4V2Y3W4Y2VY6V3W4NW3
C2I10O30W2O5W11O44W4O26W6I10RW3N34O23V2Y2VW2C2O53YVYV7WVYVY2V8Y6V10W2VI10W6I10W6C7UC6W2V14XV31W2
V12W20V4YO47VYV5YVY5VY2O8WC2I10C7N10V9N9C3V2YO30YV4Y2V2YV3O2I10O44VYV2Y3VYV3Y2W8C4O36Y8V8Y2V2W3
C5I10W3O3I10O30U6C2M9JMW5J43W2J3C8W8V3CV13YV7O4VO6VO2YV2OW5M44U63M13UM34U37V64JMJMJMJMJMJMJMJMJM
JMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJM
JMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJM9JMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJ
MJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJM9J8M6W2J6W2M8J8M8J8M6W2J6W2M8WJWJWJWJM8J8M14W2M8T8M8T8M8
T8M5WM2J4TKMK3M3WM2J4TK3M4W2M2J4WK3M8J5K3W2M3WM2J4TK2WB11Q5H6C2PSEP2SEPC8abQ5BC9PSC4L2C3GEFC11GC
LC10BQ5WQ10RUW2R6G3EFUR10G3EFWU13W3D34W14V13X4VX3V12W15N2JN4JN2MJ3M2J3MNJN2GJ5N6JNJNJNJ4NMJ4MO4M
N2M2J2G5JM4NGN2MNR16Z35JMZ4RN2W4G5N5G2N4GN2GN2GN7GN31G2N2GNGN31G268N8EFEFN20G2N7EFN81GN30G25N40
G6N72W22N11W21R60N78R22N183GN9GN54G8N111GN248EFEFEFEFEFEFEFR30N44G5EFG31EFEFEFEFEFG16N256G131EFE
FEFEFEFEFEFEFEFEFEFG63EFEFG32EFG258N48G21N2G6N39W2N138J48M48JMJ3M2JMJMJMJ4MJM2JM6U2J3MJMJMJMJMJM
JMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJM2N6JMJM
V3JMW5C4RC2M38WMW5MW2O56W7UCW14VO23W9O7WO7WO7WO7WO7WO7WO7WO7WV32C2PSPSC3PSCPSC9HC2HCPSC2PSEFEFEF
EFC5UC10H2C4HCEC13N2C3EFEFEFEFHW34N26WN89W12N214W26N16BC3NUOZEFEFEFEFEFN2EFEFEFEFHEF2NZ9V4Y2HU5
N2Z3UOCN2WO86W2V2K2U2OHO90CU3OW5O43WO94WN2R4N10O32N38W9NO16N31WR10N30R8NR15N32R10N39R15N320O6592
N64O21013UO1143W3N55W9O40U6C2O268UC3O16I10O2W20JMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMOV
X3CV10CUJMJMJMJMJMJMJMJMJMJMJMJMJMJMU2V2O70Z10V2C6W8K23U9K2JMJMJMJMJMJMJM3JMJMJMJMJMJMJMJMJMJMJM
JMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMJMUM8JMJMJ2MJMJMJMJMUK2JMJMOJMJM3JMJMJMJMJMJMJMJMJMJMJ5MJ5
MJMJMJMJMJMJMJMJ4MJMJ2MJMJMJMJMJMJMJMJW20U4JMOU2MO7VO3VO4VO23Y2V2YN4VW3R6N2DNW6O52C4W8Y2O50Y16V2
W8C2I10W6V18O6C3OCO2VI10O28V8C2O23V11Y2W11CO29W3V3YO47VY2V4Y2V2Y3C13WUI10W4C2O5VUO9I10O5WO41V6Y2
V2Y2V2W9O3VO8VYW2I10W2C4O16UO6N3OYVYO50VOV3O2V2O5V2OVOW24O2UC2O11YV2Y2C2OU2YVW10O6W2O6W2O6W9O7W
O7WM43KU4M9UK2W4M80O35Y2VY2VY2CYVW2I10W6O11172W12O23W4O49W4c2048d6400O366W2O106W38M7W12M5W5OVO10
GO13WO5WOWO2WO2WO108K17N16O363FEN16O64N2O54N8W32O12DN3V16C7EFCW6V16CH2L2EFEFEFEFEFEFEFEFC2EFC4L3
C3WC4HEFEFEFC3GHG3WCDC2W4O5WO135W2QWC3DC3EFCGCHC2I10C2G3C2J26ECFKLKM26EGFGEFCEFC2O10UO45U2O31W3
O6W2O6W2O6W2O3W3D2GKND2WNG4N2W10Q3N2W2O12WO26WO19WO2WO15W2O14W34O123W5C3W4R45W3N9Z53R4N17R2N3W
N13W3NW47N45VW130O29W3O49W15VR27W4O32R4W9O20ZO8ZW5O38V5W5O30WCO36W4O8CZ5W42J40M40O78W2I10W6J36W4
M36W4O40W8O52W11CJ11WJ15WJ7WJ2WM11WM15WM7WM2W3O52W12O311W9O22W10O8W24U6WU42WU9W69O6W2OWO44WO2W3O
W2O23WCR8O23N2R7O31W8R9W48O19WO2W5R5O22R6W3CO26W5CO26W38O56W4R2O2R16W2R46OV3WV2W5V4O4WO3WO29W2V3
W4VR9W7C9W7O29R2CO29R3W32O8NO28V2W4R5C7W9O54W3C7O22W2R8O19W5R8O18W7C4W12R7W80O73W55J51W13M51W7R6
O36V4W8I10W6I10O4UOJ22W3V5HUM22W8G2W208R31WO42WV2HW2O2W16O3UO2W8CN8W33V6O29R10OW8O22V11R4C5W22
O18V4C4W38O21R7W20O23W9YVYO53V15C7W4R20I10VO2V2OW9V3YO45Y3V4Y2V2C2QC4VW10QW2O25W7I10W6V3O36V5YV8
WI10C4OY2OW8O35VC2OW9V2YO48Y3V9Y2O4C4V4CYVI10OCOC3WR20W11O18WO25Y3V3Y2VYV2C6VO2VW62O7WOWO4WO15W
O10CW6O47VY3V8W5I10W6V2Y2WO8W2O2W2O22WO7WO2WO5WV2OY2VY4W2Y2W2Y3W2OW6YW5O5Y2W2V7W3V5W11O10WOW2OW
O38WOY3V6WYW2YWY4WY2VYVOVOC2WC2W8V2W29O53Y3V8Y2V3YVO4C5I10C2WCVO3W30O48Y3V6YVY4V2YV2O2COW8I10
W166O47Y3V4W2Y4V2YV2C23O4V2W34O48Y3V8Y2VYV2C3OW11I10W6C13W19O43VYVY2V6YVOCW6I10W6I20W28O27W2VYV
Y2V4YV5W4I10R2C3NO7W185O44Y3V9YV2CW100J32M32I10R9W12O8W2OW2O8WO2WO24Y6WY2W2V2YVOYOYVC3W9I10W70O8
W2O39Y3V4W2V2Y4VOCOYW27OV10O40V6YOV4C8VW8OV6Y2V3O46V13YV2C3OC5W13O73W7C10W86VYV3YVYW88O33CW14I10
W6O9WO37YV7WV6YVOC5W10I10R19W3C2O30W2V22WYV7YV2YV2W73O7WO2WO38V6W3VWV2WV7OVW8I10W6O6WO2WO32Y5WV2
WY2VYVOW7I10W6O41UO2W4I10W246O19V2Y2C2W7V2OYO13WO34Y2V5W3Y2VYVC13I10VW85OW15R21N8D4N17W13CO922
W102Z111WC5W11O196W2636O97C2W13O1072Q16VO6V15W10O3995W5O583W6841O30V12Y3V3I10W1734O569W7O31WI10
W4C2O79WI10W6O30W2V5CW10O48V7C5N4U4CNW10I10WR7WO21W5O19W432U3O40U2C3I10W198J32M32R23C4W5J25W2M25
W44O75W4VOY55W7V4U13W64U2CUVW11Y2U2Z3W9O7382W41O32W97O115W8701U4WU7WU2WO291W15OW29O3W2OW14O4W8
O396W2308O107W5O13W3O9W7O10W2NV2CQ4W3932N240I10N3W3N436W6N23W15N16GW15V46W2V23W9N116W60N246W10
N39W2N60Y2V3N3Y6Q8V8N2V7N30V4N61W21N66V3NW122R20W12R20W12N87W9R25W135J26M26J26M7WM18J26M26JWJ2W2
JW2J2W2J4WJ8M4WMWM7WM11J26M26J2WJ4W2J8WJ7WM26J2WJ4WJ5WJW3J7WM26J26M26J26M26J26M26J26M26J26M26J26
M28W2J25GM25GM6J25GM25GM6J25GM25GM6J25GM25GM6J25GM25GM6JMW2I50N512V55N4V50N8VN14VN2C5W15V5WV15
W1104M10OM20W6M6W213V7WV17W2V7WV2WV5W5U62W33VW112O45W3V7U7W2I10W4ONW320O30VW17O44V4I10W5DW464O27
UV4I10W214O30V2OI10W4CW192O31WO3VO2VO7V2O5VW8OUW224O7WO4WO2WO15WO197W2R9V7W41J34M34V7UW4I10W4C2
W785R59NR3DR4W76R45NR15W194O4WO27WO2WOW2OWO10WO4WOWOW6OW4OWOWOWO3WO2WOW2OWOWOWOWOWO2WOW2O4WO7WO4
WO4WOWO10WO17W5O3WO5WO17W52G2W270N44W4N100W12N15W2N15WN15WN37W10R13N161W56N29W13N44W4N9W7N2W14N6
W154N251K5N729W3N17W3N13W3N218W6N12W4NW15N12W4N56W8N10W6N40W8N30W2N12W4N2W14G9W39N344W8N14W2N13
W3N11W3N57WNW4N16W2N12W4N10W7N147WN92I10NW1029O42720W32O4382W2O5774W2O7473W15O622W2466O542W1506
O4939W5O8490W707463QW30Q96W128V240W65040d65534W2d65534W2
]]
-- The simple case mappings in runs: first,count,step,distance (hexadecimal).
local UPPER = [[
61,1a,1,-20 b5,1,1,2e7 e0,17,1,-20 f8,7,1,-20 ff,1,1,79 101,18,2,-1 131,1,1,-e8 133,3,2,-1
13a,8,2,-1 14b,17,2,-1 17a,3,2,-1 17f,1,1,-12c 180,1,1,c3 183,2,2,-1 188,1,1,-1 18c,1,1,-1
192,1,1,-1 195,1,1,61 199,1,1,-1 19a,1,1,a3 19b,1,1,a641 19e,1,1,82 1a1,3,2,-1 1a8,1,1,-1
1ad,1,1,-1 1b0,1,1,-1 1b4,2,2,-1 1b9,1,1,-1 1bd,1,1,-1 1bf,1,1,38 1c5,1,1,-1 1c6,1,1,-2
1c8,1,1,-1 1c9,1,1,-2 1cb,1,1,-1 1cc,1,1,-2 1ce,8,2,-1 1dd,1,1,-4f 1df,9,2,-1 1f2,1,1,-1
1f3,1,1,-2 1f5,1,1,-1 1f9,14,2,-1 223,9,2,-1 23c,1,1,-1 23f,2,1,2a3f 242,1,1,-1 247,5,2,-1
250,1,1,2a1f 251,1,1,2a1c 252,1,1,2a1e 253,1,1,-d2 254,1,1,-ce 256,2,1,-cd 259,1,1,-ca
25b,1,1,-cb 25c,1,1,a54f 260,1,1,-cd 261,1,1,a54b 263,1,1,-cf 264,1,1,a567 265,1,1,a528
266,1,1,a544 268,1,1,-d1 269,1,1,-d3 26a,1,1,a544 26b,1,1,29f7 26c,1,1,a541 26f,1,1,-d3
271,1,1,29fd 272,1,1,-d5 275,1,1,-d6 27d,1,1,29e7 280,1,1,-da 282,1,1,a543 283,1,1,-da
287,1,1,a52a 288,1,1,-da 289,1,1,-45 28a,2,1,-d9 28c,1,1,-47 292,1,1,-db 29d,1,1,a515
29e,1,1,a512 345,1,1,54 371,2,2,-1 377,1,1,-1 37b,3,1,82 3ac,1,1,-26 3ad,3,1,-25 3b1,11,1,-20
3c2,1,1,-1f 3c3,9,1,-20 3cc,1,1,-40 3cd,2,1,-3f 3d0,1,1,-3e 3d1,1,1,-39 3d5,1,1,-2f 3d6,1,1,-36
3d7,1,1,-8 3d9,c,2,-1 3f0,1,1,-56 3f1,1,1,-50 3f2,1,1,7 3f3,1,1,-74 3f5,1,1,-60 3f8,1,1,-1
3fb,1,1,-1 430,20,1,-20 450,10,1,-50 461,11,2,-1 48b,1b,2,-1 4c2,7,2,-1 4cf,1,1,-f 4d1,30,2,-1
561,26,1,-30 10d0,2b,1,bc0 10fd,3,1,bc0 13f8,6,1,-8 1c80,1,1,-186e 1c81,1,1,-186d
1c82,1,1,-1864 1c83,2,1,-1862 1c85,1,1,-1863 1c86,1,1,-185c 1c87,1,1,-1825 1c88,1,1,89c2
1c8a,1,1,-1 1d79,1,1,8a04 1d7d,1,1,ee6 1d8e,1,1,8a38 1e01,4b,2,-1 1e9b,1,1,-3b 1ea1,30,2,-1
1f00,8,1,8 1f10,6,1,8 1f20,8,1,8 1f30,8,1,8 1f40,6,1,8 1f51,4,2,8 1f60,8,1,8 1f70,2,1,4a
1f72,4,1,56 1f76,2,1,64 1f78,2,1,80 1f7a,2,1,70 1f7c,2,1,7e 1f80,8,1,8 1f90,8,1,8 1fa0,8,1,8
1fb0,2,1,8 1fb3,1,1,9 1fbe,1,1,-1c25 1fc3,1,1,9 1fd0,2,1,8 1fe0,2,1,8 1fe5,1,1,7 1ff3,1,1,9
214e,1,1,-1c 2170,10,1,-10 2184,1,1,-1 24d0,1a,1,-1a 2c30,30,1,-30 2c61,1,1,-1 2c65,1,1,-2a2b
2c66,1,1,-2a28 2c68,3,2,-1 2c73,1,1,-1 2c76,1,1,-1 2c81,32,2,-1 2cec,2,2,-1 2cf3,1,1,-1
2d00,26,1,-1c60 2d27,1,1,-1c60 2d2d,1,1,-1c60 a641,17,2,-1 a681,e,2,-1 a723,7,2,-1 a733,1f,2,-1
a77a,2,2,-1 a77f,5,2,-1 a78c,1,1,-1 a791,2,2,-1 a794,1,1,30 a797,a,2,-1 a7b5,8,2,-1 a7c8,2,2,-1
a7cd,8,2,-1 a7f6,1,1,-1 ab53,1,1,-3a0 ab70,50,1,-97d0 ff41,1a,1,-20 10428,28,1,-28
104d8,24,1,-28 10597,b,1,-27 105a3,f,1,-27 105b3,7,1,-27 105bb,2,1,-27 10cc0,33,1,-40
10d70,16,1,-20 118c0,20,1,-20 16e60,20,1,-20 16ebb,19,1,-1b 1e922,22,1,-22
]]
local LOWER = [[
41,1a,1,20 c0,17,1,20 d8,7,1,20 100,18,2,1 130,1,1,-c7 132,3,2,1 139,8,2,1 14a,17,2,1
178,1,1,-79 179,3,2,1 181,1,1,d2 182,2,2,1 186,1,1,ce 187,1,1,1 189,2,1,cd 18b,1,1,1 18e,1,1,4f
18f,1,1,ca 190,1,1,cb 191,1,1,1 193,1,1,cd 194,1,1,cf 196,1,1,d3 197,1,1,d1 198,1,1,1
19c,1,1,d3 19d,1,1,d5 19f,1,1,d6 1a0,3,2,1 1a6,1,1,da 1a7,1,1,1 1a9,1,1,da 1ac,1,1,1 1ae,1,1,da
1af,1,1,1 1b1,2,1,d9 1b3,2,2,1 1b7,1,1,db 1b8,1,1,1 1bc,1,1,1 1c4,1,1,2 1c5,1,1,1 1c7,1,1,2
1c8,1,1,1 1ca,1,1,2 1cb,9,2,1 1de,9,2,1 1f1,1,1,2 1f2,2,2,1 1f6,1,1,-61 1f7,1,1,-38 1f8,14,2,1
220,1,1,-82 222,9,2,1 23a,1,1,2a2b 23b,1,1,1 23d,1,1,-a3 23e,1,1,2a28 241,1,1,1 243,1,1,-c3
244,1,1,45 245,1,1,47 246,5,2,1 370,2,2,1 376,1,1,1 37f,1,1,74 386,1,1,26 388,3,1,25 38c,1,1,40
38e,2,1,3f 391,11,1,20 3a3,9,1,20 3cf,1,1,8 3d8,c,2,1 3f4,1,1,-3c 3f7,1,1,1 3f9,1,1,-7
3fa,1,1,1 3fd,3,1,-82 400,10,1,50 410,20,1,20 460,11,2,1 48a,1b,2,1 4c0,1,1,f 4c1,7,2,1
4d0,30,2,1 531,26,1,30 10a0,26,1,1c60 10c7,1,1,1c60 10cd,1,1,1c60 13a0,50,1,97d0 13f0,6,1,8
1c89,1,1,1 1c90,2b,1,-bc0 1cbd,3,1,-bc0 1e00,4b,2,1 1e9e,1,1,-1dbf 1ea0,30,2,1 1f08,8,1,-8
1f18,6,1,-8 1f28,8,1,-8 1f38,8,1,-8 1f48,6,1,-8 1f59,4,2,-8 1f68,8,1,-8 1f88,8,1,-8 1f98,8,1,-8
1fa8,8,1,-8 1fb8,2,1,-8 1fba,2,1,-4a 1fbc,1,1,-9 1fc8,4,1,-56 1fcc,1,1,-9 1fd8,2,1,-8
1fda,2,1,-64 1fe8,2,1,-8 1fea,2,1,-70 1fec,1,1,-7 1ff8,2,1,-80 1ffa,2,1,-7e 1ffc,1,1,-9
2126,1,1,-1d5d 212a,1,1,-20bf 212b,1,1,-2046 2132,1,1,1c 2160,10,1,10 2183,1,1,1 24b6,1a,1,1a
2c00,30,1,30 2c60,1,1,1 2c62,1,1,-29f7 2c63,1,1,-ee6 2c64,1,1,-29e7 2c67,3,2,1 2c6d,1,1,-2a1c
2c6e,1,1,-29fd 2c6f,1,1,-2a1f 2c70,1,1,-2a1e 2c72,1,1,1 2c75,1,1,1 2c7e,2,1,-2a3f 2c80,32,2,1
2ceb,2,2,1 2cf2,1,1,1 a640,17,2,1 a680,e,2,1 a722,7,2,1 a732,1f,2,1 a779,2,2,1 a77d,1,1,-8a04
a77e,5,2,1 a78b,1,1,1 a78d,1,1,-a528 a790,2,2,1 a796,a,2,1 a7aa,1,1,-a544 a7ab,1,1,-a54f
a7ac,1,1,-a54b a7ad,1,1,-a541 a7ae,1,1,-a544 a7b0,1,1,-a512 a7b1,1,1,-a52a a7b2,1,1,-a515
a7b3,1,1,3a0 a7b4,8,2,1 a7c4,1,1,-30 a7c5,1,1,-a543 a7c6,1,1,-8a38 a7c7,2,2,1 a7cb,1,1,-a567
a7cc,8,2,1 a7dc,1,1,-a641 a7f5,1,1,1 ff21,1a,1,20 10400,28,1,28 104b0,24,1,28 10570,b,1,27
1057c,f,1,27 1058c,7,1,27 10594,2,1,27 10c80,33,1,40 10d50,16,1,20 118a0,20,1,20 16e40,20,1,20
16ea0,19,1,1b 1e900,22,1,22
]]
-- name=from-to
local BLOCKS = [[
BasicLatin=0000-007F Latin-1Supplement=0080-00FF LatinExtended-A=0100-017F
LatinExtended-B=0180-024F IPAExtensions=0250-02AF SpacingModifierLetters=02B0-02FF
CombiningDiacriticalMarks=0300-036F GreekandCoptic=0370-03FF Cyrillic=0400-04FF
CyrillicSupplement=0500-052F Armenian=0530-058F Hebrew=0590-05FF Arabic=0600-06FF
Syriac=0700-074F ArabicSupplement=0750-077F Thaana=0780-07BF NKo=07C0-07FF Samaritan=0800-083F
Mandaic=0840-085F SyriacSupplement=0860-086F ArabicExtended-B=0870-089F
ArabicExtended-A=08A0-08FF Devanagari=0900-097F Bengali=0980-09FF Gurmukhi=0A00-0A7F
Gujarati=0A80-0AFF Oriya=0B00-0B7F Tamil=0B80-0BFF Telugu=0C00-0C7F Kannada=0C80-0CFF
Malayalam=0D00-0D7F Sinhala=0D80-0DFF Thai=0E00-0E7F Lao=0E80-0EFF Tibetan=0F00-0FFF
Myanmar=1000-109F Georgian=10A0-10FF HangulJamo=1100-11FF Ethiopic=1200-137F
EthiopicSupplement=1380-139F Cherokee=13A0-13FF UnifiedCanadianAboriginalSyllabics=1400-167F
Ogham=1680-169F Runic=16A0-16FF Tagalog=1700-171F Hanunoo=1720-173F Buhid=1740-175F
Tagbanwa=1760-177F Khmer=1780-17FF Mongolian=1800-18AF
UnifiedCanadianAboriginalSyllabicsExtended=18B0-18FF Limbu=1900-194F TaiLe=1950-197F
NewTaiLue=1980-19DF KhmerSymbols=19E0-19FF Buginese=1A00-1A1F TaiTham=1A20-1AAF
CombiningDiacriticalMarksExtended=1AB0-1AFF Balinese=1B00-1B7F Sundanese=1B80-1BBF
Batak=1BC0-1BFF Lepcha=1C00-1C4F OlChiki=1C50-1C7F CyrillicExtended-C=1C80-1C8F
GeorgianExtended=1C90-1CBF SundaneseSupplement=1CC0-1CCF VedicExtensions=1CD0-1CFF
PhoneticExtensions=1D00-1D7F PhoneticExtensionsSupplement=1D80-1DBF
CombiningDiacriticalMarksSupplement=1DC0-1DFF LatinExtendedAdditional=1E00-1EFF
GreekExtended=1F00-1FFF GeneralPunctuation=2000-206F SuperscriptsandSubscripts=2070-209F
CurrencySymbols=20A0-20CF CombiningDiacriticalMarksforSymbols=20D0-20FF
LetterlikeSymbols=2100-214F NumberForms=2150-218F Arrows=2190-21FF
MathematicalOperators=2200-22FF MiscellaneousTechnical=2300-23FF ControlPictures=2400-243F
OpticalCharacterRecognition=2440-245F EnclosedAlphanumerics=2460-24FF BoxDrawing=2500-257F
BlockElements=2580-259F GeometricShapes=25A0-25FF MiscellaneousSymbols=2600-26FF
Dingbats=2700-27BF MiscellaneousMathematicalSymbols-A=27C0-27EF SupplementalArrows-A=27F0-27FF
BraillePatterns=2800-28FF SupplementalArrows-B=2900-297F
MiscellaneousMathematicalSymbols-B=2980-29FF SupplementalMathematicalOperators=2A00-2AFF
MiscellaneousSymbolsandArrows=2B00-2BFF Glagolitic=2C00-2C5F LatinExtended-C=2C60-2C7F
Coptic=2C80-2CFF GeorgianSupplement=2D00-2D2F Tifinagh=2D30-2D7F EthiopicExtended=2D80-2DDF
CyrillicExtended-A=2DE0-2DFF SupplementalPunctuation=2E00-2E7F CJKRadicalsSupplement=2E80-2EFF
KangxiRadicals=2F00-2FDF IdeographicDescriptionCharacters=2FF0-2FFF
CJKSymbolsandPunctuation=3000-303F Hiragana=3040-309F Katakana=30A0-30FF Bopomofo=3100-312F
HangulCompatibilityJamo=3130-318F Kanbun=3190-319F BopomofoExtended=31A0-31BF
CJKStrokes=31C0-31EF KatakanaPhoneticExtensions=31F0-31FF EnclosedCJKLettersandMonths=3200-32FF
CJKCompatibility=3300-33FF CJKUnifiedIdeographsExtensionA=3400-4DBF
YijingHexagramSymbols=4DC0-4DFF CJKUnifiedIdeographs=4E00-9FFF YiSyllables=A000-A48F
YiRadicals=A490-A4CF Lisu=A4D0-A4FF Vai=A500-A63F CyrillicExtended-B=A640-A69F Bamum=A6A0-A6FF
ModifierToneLetters=A700-A71F LatinExtended-D=A720-A7FF SylotiNagri=A800-A82F
CommonIndicNumberForms=A830-A83F Phags-pa=A840-A87F Saurashtra=A880-A8DF
DevanagariExtended=A8E0-A8FF KayahLi=A900-A92F Rejang=A930-A95F HangulJamoExtended-A=A960-A97F
Javanese=A980-A9DF MyanmarExtended-B=A9E0-A9FF Cham=AA00-AA5F MyanmarExtended-A=AA60-AA7F
TaiViet=AA80-AADF MeeteiMayekExtensions=AAE0-AAFF EthiopicExtended-A=AB00-AB2F
LatinExtended-E=AB30-AB6F CherokeeSupplement=AB70-ABBF MeeteiMayek=ABC0-ABFF
HangulSyllables=AC00-D7AF HangulJamoExtended-B=D7B0-D7FF HighSurrogates=D800-DB7F
HighPrivateUseSurrogates=DB80-DBFF LowSurrogates=DC00-DFFF PrivateUseArea=E000-F8FF
CJKCompatibilityIdeographs=F900-FAFF AlphabeticPresentationForms=FB00-FB4F
ArabicPresentationForms-A=FB50-FDFF VariationSelectors=FE00-FE0F VerticalForms=FE10-FE1F
CombiningHalfMarks=FE20-FE2F CJKCompatibilityForms=FE30-FE4F SmallFormVariants=FE50-FE6F
ArabicPresentationForms-B=FE70-FEFF HalfwidthandFullwidthForms=FF00-FFEF Specials=FFF0-FFFF
LinearBSyllabary=10000-1007F LinearBIdeograms=10080-100FF AegeanNumbers=10100-1013F
AncientGreekNumbers=10140-1018F AncientSymbols=10190-101CF PhaistosDisc=101D0-101FF
Lycian=10280-1029F Carian=102A0-102DF CopticEpactNumbers=102E0-102FF OldItalic=10300-1032F
Gothic=10330-1034F OldPermic=10350-1037F Ugaritic=10380-1039F OldPersian=103A0-103DF
Deseret=10400-1044F Shavian=10450-1047F Osmanya=10480-104AF Osage=104B0-104FF
Elbasan=10500-1052F CaucasianAlbanian=10530-1056F Vithkuqi=10570-105BF Todhri=105C0-105FF
LinearA=10600-1077F LatinExtended-F=10780-107BF CypriotSyllabary=10800-1083F
ImperialAramaic=10840-1085F Palmyrene=10860-1087F Nabataean=10880-108AF Hatran=108E0-108FF
Phoenician=10900-1091F Lydian=10920-1093F Sidetic=10940-1095F MeroiticHieroglyphs=10980-1099F
MeroiticCursive=109A0-109FF Kharoshthi=10A00-10A5F OldSouthArabian=10A60-10A7F
OldNorthArabian=10A80-10A9F Manichaean=10AC0-10AFF Avestan=10B00-10B3F
InscriptionalParthian=10B40-10B5F InscriptionalPahlavi=10B60-10B7F PsalterPahlavi=10B80-10BAF
OldTurkic=10C00-10C4F OldHungarian=10C80-10CFF HanifiRohingya=10D00-10D3F Garay=10D40-10D8F
RumiNumeralSymbols=10E60-10E7F Yezidi=10E80-10EBF ArabicExtended-C=10EC0-10EFF
OldSogdian=10F00-10F2F Sogdian=10F30-10F6F OldUyghur=10F70-10FAF Chorasmian=10FB0-10FDF
Elymaic=10FE0-10FFF Brahmi=11000-1107F Kaithi=11080-110CF SoraSompeng=110D0-110FF
Chakma=11100-1114F Mahajani=11150-1117F Sharada=11180-111DF SinhalaArchaicNumbers=111E0-111FF
Khojki=11200-1124F Multani=11280-112AF Khudawadi=112B0-112FF Grantha=11300-1137F
Tulu-Tigalari=11380-113FF Newa=11400-1147F Tirhuta=11480-114DF Siddham=11580-115FF
Modi=11600-1165F MongolianSupplement=11660-1167F Takri=11680-116CF
MyanmarExtended-C=116D0-116FF Ahom=11700-1174F Dogra=11800-1184F WarangCiti=118A0-118FF
DivesAkuru=11900-1195F Nandinagari=119A0-119FF ZanabazarSquare=11A00-11A4F Soyombo=11A50-11AAF
UnifiedCanadianAboriginalSyllabicsExtended-A=11AB0-11ABF PauCinHau=11AC0-11AFF
DevanagariExtended-A=11B00-11B5F SharadaSupplement=11B60-11B7F Sunuwar=11BC0-11BFF
Bhaiksuki=11C00-11C6F Marchen=11C70-11CBF MasaramGondi=11D00-11D5F GunjalaGondi=11D60-11DAF
TolongSiki=11DB0-11DEF Makasar=11EE0-11EFF Kawi=11F00-11F5F LisuSupplement=11FB0-11FBF
TamilSupplement=11FC0-11FFF Cuneiform=12000-123FF CuneiformNumbersandPunctuation=12400-1247F
EarlyDynasticCuneiform=12480-1254F Cypro-Minoan=12F90-12FFF EgyptianHieroglyphs=13000-1342F
EgyptianHieroglyphFormatControls=13430-1345F EgyptianHieroglyphsExtended-A=13460-143FF
AnatolianHieroglyphs=14400-1467F GurungKhema=16100-1613F BamumSupplement=16800-16A3F
Mro=16A40-16A6F Tangsa=16A70-16ACF BassaVah=16AD0-16AFF PahawhHmong=16B00-16B8F
KiratRai=16D40-16D7F Medefaidrin=16E40-16E9F BeriaErfe=16EA0-16EDF Miao=16F00-16F9F
IdeographicSymbolsandPunctuation=16FE0-16FFF Tangut=17000-187FF TangutComponents=18800-18AFF
KhitanSmallScript=18B00-18CFF TangutSupplement=18D00-18D7F
TangutComponentsSupplement=18D80-18DFF KanaExtended-B=1AFF0-1AFFF KanaSupplement=1B000-1B0FF
KanaExtended-A=1B100-1B12F SmallKanaExtension=1B130-1B16F Nushu=1B170-1B2FF
Duployan=1BC00-1BC9F ShorthandFormatControls=1BCA0-1BCAF
SymbolsforLegacyComputingSupplement=1CC00-1CEBF MiscellaneousSymbolsSupplement=1CEC0-1CEFF
ZnamennyMusicalNotation=1CF00-1CFCF ByzantineMusicalSymbols=1D000-1D0FF
MusicalSymbols=1D100-1D1FF AncientGreekMusicalNotation=1D200-1D24F KaktovikNumerals=1D2C0-1D2DF
MayanNumerals=1D2E0-1D2FF TaiXuanJingSymbols=1D300-1D35F CountingRodNumerals=1D360-1D37F
MathematicalAlphanumericSymbols=1D400-1D7FF SuttonSignWriting=1D800-1DAAF
LatinExtended-G=1DF00-1DFFF GlagoliticSupplement=1E000-1E02F CyrillicExtended-D=1E030-1E08F
NyiakengPuachueHmong=1E100-1E14F Toto=1E290-1E2BF Wancho=1E2C0-1E2FF NagMundari=1E4D0-1E4FF
OlOnal=1E5D0-1E5FF TaiYo=1E6C0-1E6FF EthiopicExtended-B=1E7E0-1E7FF MendeKikakui=1E800-1E8DF
Adlam=1E900-1E95F IndicSiyaqNumbers=1EC70-1ECBF OttomanSiyaqNumbers=1ED00-1ED4F
ArabicMathematicalAlphabeticSymbols=1EE00-1EEFF MahjongTiles=1F000-1F02F
DominoTiles=1F030-1F09F PlayingCards=1F0A0-1F0FF EnclosedAlphanumericSupplement=1F100-1F1FF
EnclosedIdeographicSupplement=1F200-1F2FF MiscellaneousSymbolsandPictographs=1F300-1F5FF
Emoticons=1F600-1F64F OrnamentalDingbats=1F650-1F67F TransportandMapSymbols=1F680-1F6FF
AlchemicalSymbols=1F700-1F77F GeometricShapesExtended=1F780-1F7FF
SupplementalArrows-C=1F800-1F8FF SupplementalSymbolsandPictographs=1F900-1F9FF
ChessSymbols=1FA00-1FA6F SymbolsandPictographsExtended-A=1FA70-1FAFF
SymbolsforLegacyComputing=1FB00-1FBFF CJKUnifiedIdeographsExtensionB=20000-2A6DF
CJKUnifiedIdeographsExtensionC=2A700-2B73F CJKUnifiedIdeographsExtensionD=2B740-2B81F
CJKUnifiedIdeographsExtensionE=2B820-2CEAF CJKUnifiedIdeographsExtensionF=2CEB0-2EBEF
CJKUnifiedIdeographsExtensionI=2EBF0-2EE5F CJKCompatibilityIdeographsSupplement=2F800-2FA1F
CJKUnifiedIdeographsExtensionG=30000-3134F CJKUnifiedIdeographsExtensionH=31350-323AF
CJKUnifiedIdeographsExtensionJ=323B0-3347F Tags=E0000-E007F
VariationSelectorsSupplement=E0100-E01EF SupplementaryPrivateUseArea-A=F0000-FFFFF
SupplementaryPrivateUseArea-B=100000-10FFFF
]]

-- XML Schema's names of blocks that Unicode has renamed.
local OLD_BLOCKS = {
  Greek = "GreekandCoptic",
  CombiningMarksforSymbols = "CombiningDiacriticalMarksforSymbols",
  PrivateUse = "PrivateUseArea",
}

local MAX = 0x10FFFF

local by_category

-- { Lu = { from, to, from, to, ... }, ... }, and the same of L, M, ...
local function categories()
  if by_category then
    return by_category
  end
  local names, out = {}, {}
  for name in NAMES:gmatch("%a+") do
    names[#names + 1] = name
  end
  local function add(name, from, to)
    local list = out[name]
    if not list then
      list = {}
      out[name] = list
    end
    if list[#list] == from - 1 then
      list[#list] = to
    else
      list[#list + 1], list[#list + 2] = from, to
    end
  end
  local at = 0
  for letter, count in CATEGORIES:gmatch("(%a)(%d*)") do
    local b = letter:byte()
    local name = names[b <= 90 and b - 64 or b - 70]
    local to = at + (tonumber(count) or 1) - 1
    add(name, at, to)
    add(name:sub(1, 1), at, to)
    at = to + 1
  end
  by_category = out
  return out
end

---The characters of a general category ("Lu") or a group of them ("L"): { from, to, from,
---to, ... } in order, not to be changed; nil when there is no such category.
---@param name string
---@return integer[]?
function M.category(name)
  return categories()[name]
end

---A block's first and last character, by its name without spaces ("BasicLatin").
---@param name string
---@return integer? from
---@return integer? to
function M.block(name)
  name = OLD_BLOCKS[name] or name
  for n, from, to in BLOCKS:gmatch("(%S+)=(%x+)-(%x+)") do
    if n == name then
      return tonumber(from, 16), tonumber(to, 16)
    end
  end
  return nil
end

local function mapping(text)
  local map = {}
  for from, count, step, distance in text:gmatch("(%x+),(%x+),(%d),(-?%x+)") do
    local c, by = tonumber(from, 16), tonumber((distance:gsub("^-", "")), 16)
    if distance:sub(1, 1) == "-" then
      by = -by
    end
    for _ = 1, tonumber(count, 16) do
      map[c] = c + by
      c = c + tonumber(step)
    end
  end
  return map
end

local upper_map, lower_map

---@param cp integer
---@return integer
function M.upper(cp)
  upper_map = upper_map or mapping(UPPER)
  return upper_map[cp] or cp
end

---@param cp integer
---@return integer
function M.lower(cp)
  lower_map = lower_map or mapping(LOWER)
  return lower_map[cp] or cp
end

local variants

---The characters that have case variants, each with all of them and itself: those whose
---lower case, or whose upper case, is the same (XQuery's rule for the flag i).
---@return table<integer, integer[]>
function M.variants()
  if variants then
    return variants
  end
  M.upper(0)
  M.lower(0)
  local out = {}
  for _, map in ipairs({ lower_map, upper_map }) do
    local groups = {} -- by what they map to
    for c, to in pairs(map) do
      groups[to] = groups[to] or { to }
      table.insert(groups[to], c)
    end
    for _, group in pairs(groups) do
      for _, c in ipairs(group) do
        out[c] = out[c] or {}
        for _, x in ipairs(group) do
          out[c][x] = true
        end
      end
    end
  end
  for c, set in pairs(out) do
    local list = {}
    for x in pairs(set) do
      list[#list + 1] = x
    end
    table.sort(list)
    out[c] = list
  end
  variants = out
  return out
end

-- A full mapping of the characters past ASCII as { [UTF-8] = UTF-8 }.
local function full(map, special)
  local out = {}
  for c, to in pairs(map) do
    if c >= 0x80 then
      out[U8.encode(c)] = U8.encode(to)
    end
  end
  for from, list in special:gmatch("(%x+)=(%S+)") do
    out[U8.encode(tonumber(from, 16))] = list:gsub("%+?(%x+)", function(x)
      return U8.encode(tonumber(x, 16))
    end)
  end
  return out
end

-- Each character past ASCII of s by the map; bytes that are not UTF-8 stay as they are.
local function mapped(s, map)
  return (
    s:gsub("[\194-\244][\128-\191][\128-\191]?[\128-\191]?", function(c)
      local to = map[c]
      if to then
        return to
      end
      -- a shorter character with bytes after it that are no part of it
      local b = c:byte()
      local n = b < 0xE0 and 2 or b < 0xF0 and 3 or 4
      return #c > n and map[c:sub(1, n)] and map[c:sub(1, n)] .. c:sub(n + 1) or nil
    end)
  )
end

local full_upper, full_lower

---Text to upper case by Unicode's full mappings, of no language ("straße" is "STRASSE").
---@param s string
---@return string
function M.to_upper(s)
  s = U8.upper(s)
  if not s:find("[\194-\244]") then
    return s
  end
  M.upper(0)
  full_upper = full_upper or full(upper_map, UPPER_SPECIAL)
  return mapped(s, full_upper)
end

-- The class of a character for a final sigma: "ignorable" (Case_Ignorable, asked first),
-- "cased", or nil.
local classes
local function class_of(cp)
  if not classes then
    classes = {}
    for name, list in pairs({
      cased = { CASED, "Lu", "Ll", "Lt" },
      ignorable = { IGNORABLE, "Mn", "Me", "Cf", "Lm", "Sk" },
    }) do
      local ranges = {}
      for from, to in list[1]:gmatch("(%x+)%-?(%x*)") do
        ranges[#ranges + 1] = tonumber(from, 16)
        ranges[#ranges + 1] = tonumber(to ~= "" and to or from, 16)
      end
      for k = 2, #list do
        for _, c in
          ipairs(M.category(list[k]) --[[@as integer[] ]])
        do
          ranges[#ranges + 1] = c
        end
      end
      classes[name] = ranges
    end
  end
  for _, name in ipairs({ "ignorable", "cased" }) do
    local ranges = classes[name]
    for k = 1, #ranges, 2 do
      if cp >= ranges[k] and cp <= ranges[k + 1] then
        return name
      end
    end
  end
  return nil
end

-- Whether the capital sigma at byte i of s ends a word (Final_Sigma): a cased character
-- before it and none after it, those that are Case_Ignorable skipped.
local function final_sigma(s, i)
  local k = i - 1
  while true do
    while k > 0 and s:byte(k) >= 0x80 and s:byte(k) < 0xC0 do
      k = k - 1
    end
    local cp = k > 0 and U8.read(s, k)
    local class = cp and class_of(cp)
    if class == "cased" then
      break
    elseif class ~= "ignorable" then
      return false
    end
    k = k - 1
  end
  k = i + 2
  while k <= #s do
    local cp, after = U8.read(s, k)
    local class = class_of(cp)
    if class ~= "ignorable" then
      return class ~= "cased"
    end
    k = after
  end
  return true
end

---Text to lower case by Unicode's full mappings, of no language; a capital sigma that ends a
---word is the final one ("ΣΑΣ" is "σας").
---@param s string
---@return string
function M.to_lower(s)
  if not s:find("[\194-\244]") then
    return U8.lower(s)
  end
  M.lower(0)
  full_lower = full_lower or full(lower_map, LOWER_SPECIAL)
  local out = s
  if s:find("\206\163", 1, true) then
    out = s:gsub("()\206\163", function(i)
      return final_sigma(s, i) and "\207\130" or nil
    end)
  end
  return mapped(U8.lower(out), full_lower)
end

M.MAX = MAX

return M
