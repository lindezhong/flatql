-- The XML Schemas that are always registered (9075-14 4.2.6, table 1): the schema for schemas (what
-- a document of XML Schema 1.0 may have, Part 1; its elements, not its types' names), that of the
-- attributes xsi:type, xsi:nil, ..., and the SQL/XML annotations' (22.1). Written for flatql.
local M = {}

local XS = 'xmlns:xs="http://www.w3.org/2001/XMLSchema"'

local function facets(names, value, more)
  local out = {}
  for name in names:gmatch("%S+") do
    out[#out + 1] = ('<xs:element name="%s"><xs:complexType><xs:complexContent>'):format(name)
      .. '<xs:extension base="xs:annotated">'
      .. ('<xs:attribute name="value" type="%s" use="required"/>'):format(value)
      .. (more or '<xs:attribute name="fixed" type="xs:boolean" default="false"/>')
      .. "</xs:extension></xs:complexContent></xs:complexType></xs:element>"
  end
  return table.concat(out)
end

local function extending(base, inside)
  return ('<xs:complexType><xs:complexContent><xs:extension base="xs:%s">'):format(base)
    .. inside
    .. "</xs:extension></xs:complexContent></xs:complexType>"
end

local function element(name, base, inside)
  return ('<xs:element name="%s">'):format(name) .. extending(base, inside) .. "</xs:element>"
end

local function words(name, list)
  local out = {}
  for w in list:gmatch("%S+") do
    out[#out + 1] = ('<xs:enumeration value="%s"/>'):format(w)
  end
  return ('<xs:simpleType name="%s"><xs:restriction base="xs:NMTOKEN">'):format(name)
    .. table.concat(out)
    .. "</xs:restriction></xs:simpleType>"
end

-- "#all" or a list of some derivations
local function set(name, list)
  return words(name .. "Word", list)
    .. ('<xs:simpleType name="%s"><xs:union>'):format(name)
    .. '<xs:simpleType><xs:restriction base="xs:token"><xs:enumeration value="#all"/>'
    .. ('</xs:restriction></xs:simpleType><xs:simpleType><xs:list itemType="xs:%sWord"/>'):format(
      name
    )
    .. "</xs:simpleType></xs:union></xs:simpleType>"
end

local OCCURS = '<xs:attributeGroup ref="xs:occurs"/>'
local FACETS = '<xs:group ref="xs:facets" minOccurs="0" maxOccurs="unbounded"/>'
local ATTRIBUTES = '<xs:group ref="xs:attrDecls"/>'
local PARTICLE = '<xs:choice minOccurs="0"><xs:element ref="xs:group"/><xs:element ref="xs:all"/>'
  .. '<xs:element ref="xs:choice"/><xs:element ref="xs:sequence"/></xs:choice>'

M.xs = table.concat({
  "<xs:schema ",
  XS,
  ' targetNamespace="http://www.w3.org/2001/XMLSchema" elementFormDefault="qualified">',
  -- the words of attributes
  words("formChoice", "qualified unqualified"),
  set("derivationSet", "extension restriction"),
  set("blockSet", "extension restriction substitution"),
  set("simpleDerivationSet", "list union restriction"),
  set("fullDerivationSet", "extension restriction list union"),
  [[<xs:simpleType name="allNNI"><xs:union memberTypes="xs:nonNegativeInteger"><xs:simpleType>
    <xs:restriction base="xs:NMTOKEN"><xs:enumeration value="unbounded"/></xs:restriction>
    </xs:simpleType></xs:union></xs:simpleType>
  <xs:simpleType name="namespaceList"><xs:union><xs:simpleType><xs:restriction base="xs:token">
    <xs:enumeration value="##any"/><xs:enumeration value="##other"/></xs:restriction>
    </xs:simpleType><xs:simpleType><xs:list><xs:simpleType><xs:union memberTypes="xs:anyURI">
    <xs:simpleType><xs:restriction base="xs:token"><xs:enumeration value="##targetNamespace"/>
    <xs:enumeration value="##local"/></xs:restriction></xs:simpleType></xs:union>
    </xs:simpleType></xs:list></xs:simpleType></xs:union></xs:simpleType>
  <xs:complexType name="openAttrs"><xs:complexContent><xs:restriction base="xs:anyType">
    <xs:anyAttribute namespace="##other" processContents="lax"/></xs:restriction>
    </xs:complexContent></xs:complexType>
  <xs:complexType name="annotated"><xs:complexContent><xs:extension base="xs:openAttrs">
    <xs:sequence><xs:element ref="xs:annotation" minOccurs="0"/></xs:sequence>
    <xs:attribute name="id" type="xs:ID"/></xs:extension></xs:complexContent></xs:complexType>
  <xs:attributeGroup name="occurs">
    <xs:attribute name="minOccurs" type="xs:nonNegativeInteger" default="1"/>
    <xs:attribute name="maxOccurs" type="xs:allNNI" default="1"/></xs:attributeGroup>
  <xs:group name="facets"><xs:choice><xs:element ref="xs:minExclusive"/>
    <xs:element ref="xs:minInclusive"/><xs:element ref="xs:maxExclusive"/>
    <xs:element ref="xs:maxInclusive"/><xs:element ref="xs:totalDigits"/>
    <xs:element ref="xs:fractionDigits"/><xs:element ref="xs:length"/>
    <xs:element ref="xs:minLength"/><xs:element ref="xs:maxLength"/>
    <xs:element ref="xs:enumeration"/><xs:element ref="xs:whiteSpace"/>
    <xs:element ref="xs:pattern"/></xs:choice></xs:group>
  <xs:group name="attrDecls"><xs:sequence><xs:choice minOccurs="0" maxOccurs="unbounded">
    <xs:element name="attribute" type="xs:localAttribute"/>
    <xs:element name="attributeGroup" type="xs:attributeGroupRef"/></xs:choice>
    <xs:element ref="xs:anyAttribute" minOccurs="0"/></xs:sequence></xs:group>
  <xs:group name="particles"><xs:choice><xs:element name="element" type="xs:localElement"/>
    <xs:element name="group" type="xs:groupRef"/><xs:element ref="xs:choice"/>
    <xs:element ref="xs:sequence"/><xs:element ref="xs:any"/></xs:choice></xs:group>
  <xs:complexType name="localSimpleType"><xs:complexContent><xs:extension base="xs:annotated">
    <xs:choice><xs:element ref="xs:restriction"/><xs:element ref="xs:list"/>
    <xs:element ref="xs:union"/></xs:choice></xs:extension></xs:complexContent></xs:complexType>
  <xs:complexType name="attributeGroupRef"><xs:complexContent><xs:extension base="xs:annotated">
    <xs:attribute name="ref" type="xs:QName" use="required"/></xs:extension></xs:complexContent>
    </xs:complexType>
  <xs:complexType name="groupRef"><xs:complexContent><xs:extension base="xs:annotated">
    <xs:attribute name="ref" type="xs:QName" use="required"/>
    <xs:attributeGroup ref="xs:occurs"/></xs:extension></xs:complexContent></xs:complexType>
  <xs:attributeGroup name="valued"><xs:attribute name="type" type="xs:QName"/>
    <xs:attribute name="default" type="xs:string"/>
    <xs:attribute name="fixed" type="xs:string"/></xs:attributeGroup>
  <xs:complexType name="localAttribute"><xs:complexContent><xs:extension base="xs:annotated">
    <xs:sequence><xs:element name="simpleType" type="xs:localSimpleType" minOccurs="0"/>
    </xs:sequence><xs:attribute name="name" type="xs:NCName"/>
    <xs:attribute name="ref" type="xs:QName"/><xs:attributeGroup ref="xs:valued"/>
    <xs:attribute name="use" default="optional"><xs:simpleType><xs:restriction base="xs:NMTOKEN">
    <xs:enumeration value="prohibited"/><xs:enumeration value="optional"/>
    <xs:enumeration value="required"/></xs:restriction></xs:simpleType></xs:attribute>
    <xs:attribute name="form" type="xs:formChoice"/></xs:extension></xs:complexContent>
    </xs:complexType>
  <xs:group name="ofElement"><xs:sequence><xs:choice minOccurs="0">
    <xs:element name="simpleType" type="xs:localSimpleType"/>
    <xs:element name="complexType" type="xs:localComplexType"/></xs:choice>
    <xs:choice minOccurs="0" maxOccurs="unbounded"><xs:element ref="xs:unique"/>
    <xs:element ref="xs:key"/><xs:element ref="xs:keyref"/></xs:choice></xs:sequence></xs:group>
  <xs:complexType name="localElement"><xs:complexContent><xs:extension base="xs:annotated">
    <xs:group ref="xs:ofElement"/><xs:attribute name="name" type="xs:NCName"/>
    <xs:attribute name="ref" type="xs:QName"/><xs:attributeGroup ref="xs:valued"/>
    <xs:attributeGroup ref="xs:occurs"/>
    <xs:attribute name="nillable" type="xs:boolean" default="false"/>
    <xs:attribute name="block" type="xs:blockSet"/>
    <xs:attribute name="form" type="xs:formChoice"/></xs:extension></xs:complexContent>
    </xs:complexType>]],
  '<xs:group name="ofComplexType"><xs:choice><xs:element ref="xs:simpleContent"/>',
  '<xs:element ref="xs:complexContent"/><xs:sequence>',
  PARTICLE:gsub('<xs:element ref="xs:group"/>', '<xs:element name="group" type="xs:groupRef"/>'),
  ATTRIBUTES,
  "</xs:sequence></xs:choice></xs:group>",
  '<xs:complexType name="localComplexType"><xs:complexContent>',
  '<xs:extension base="xs:annotated"><xs:group ref="xs:ofComplexType"/>',
  '<xs:attribute name="mixed" type="xs:boolean" default="false"/>',
  "</xs:extension></xs:complexContent></xs:complexType>",
  '<xs:complexType name="keybase"><xs:complexContent><xs:extension base="xs:annotated">',
  '<xs:sequence><xs:element ref="xs:selector"/>',
  '<xs:element ref="xs:field" maxOccurs="unbounded"/></xs:sequence>',
  '<xs:attribute name="name" type="xs:NCName" use="required"/>',
  "</xs:extension></xs:complexContent></xs:complexType>",
  '<xs:complexType name="explicitGroup"><xs:complexContent><xs:extension base="xs:annotated">',
  '<xs:group ref="xs:particles" minOccurs="0" maxOccurs="unbounded"/>',
  OCCURS,
  "</xs:extension></xs:complexContent></xs:complexType>",
  -- the document
  element(
    "schema",
    "openAttrs",
    [[<xs:sequence><xs:choice minOccurs="0" maxOccurs="unbounded"><xs:element ref="xs:include"/>
    <xs:element ref="xs:import"/><xs:element ref="xs:redefine"/><xs:element ref="xs:annotation"/>
    </xs:choice><xs:sequence minOccurs="0" maxOccurs="unbounded"><xs:choice>
    <xs:element ref="xs:simpleType"/><xs:element ref="xs:complexType"/>
    <xs:element ref="xs:group"/><xs:element ref="xs:attributeGroup"/>
    <xs:element ref="xs:element"/><xs:element ref="xs:attribute"/>
    <xs:element ref="xs:notation"/></xs:choice>
    <xs:element ref="xs:annotation" minOccurs="0" maxOccurs="unbounded"/></xs:sequence>
    </xs:sequence><xs:attribute name="targetNamespace" type="xs:anyURI"/>
    <xs:attribute name="version" type="xs:token"/>
    <xs:attribute name="finalDefault" type="xs:fullDerivationSet" default=""/>
    <xs:attribute name="blockDefault" type="xs:blockSet" default=""/>
    <xs:attribute name="attributeFormDefault" type="xs:formChoice" default="unqualified"/>
    <xs:attribute name="elementFormDefault" type="xs:formChoice" default="unqualified"/>
    <xs:attribute name="id" type="xs:ID"/>]]
  ),
  element(
    "include",
    "annotated",
    '<xs:attribute name="schemaLocation" type="xs:anyURI" use="required"/>'
  ),
  element(
    "redefine",
    "openAttrs",
    [[<xs:choice minOccurs="0" maxOccurs="unbounded"><xs:element ref="xs:annotation"/>
    <xs:element ref="xs:simpleType"/><xs:element ref="xs:complexType"/>
    <xs:element ref="xs:group"/><xs:element ref="xs:attributeGroup"/></xs:choice>
    <xs:attribute name="schemaLocation" type="xs:anyURI" use="required"/>
    <xs:attribute name="id" type="xs:ID"/>]]
  ),
  element(
    "import",
    "annotated",
    '<xs:attribute name="namespace" type="xs:anyURI"/>'
      .. '<xs:attribute name="schemaLocation" type="xs:anyURI"/>'
  ),
  [[<xs:element name="annotation">]],
  extending(
    "openAttrs",
    [[<xs:choice minOccurs="0" maxOccurs="unbounded"><xs:element ref="xs:appinfo"/>
    <xs:element ref="xs:documentation"/></xs:choice><xs:attribute name="id" type="xs:ID"/>]]
  ),
  "</xs:element>",
  [[<xs:element name="appinfo"><xs:complexType mixed="true"><xs:sequence minOccurs="0"
    maxOccurs="unbounded"><xs:any processContents="lax"/></xs:sequence>
    <xs:attribute name="source" type="xs:anyURI"/>
    <xs:anyAttribute namespace="##other" processContents="lax"/></xs:complexType></xs:element>
  <xs:element name="documentation"><xs:complexType mixed="true"><xs:sequence minOccurs="0"
    maxOccurs="unbounded"><xs:any processContents="lax"/></xs:sequence>
    <xs:attribute name="source" type="xs:anyURI"/>
    <xs:anyAttribute namespace="##other" processContents="lax"/></xs:complexType></xs:element>]],
  -- types
  '<xs:element name="simpleType">',
  extending(
    "localSimpleType",
    '<xs:attribute name="name" type="xs:NCName" use="required"/>'
      .. '<xs:attribute name="final" type="xs:simpleDerivationSet"/>'
  ),
  "</xs:element>",
  '<xs:element name="complexType">',
  extending(
    "localComplexType",
    '<xs:attribute name="name" type="xs:NCName" use="required"/>'
      .. '<xs:attribute name="abstract" type="xs:boolean" default="false"/>'
      .. '<xs:attribute name="final" type="xs:derivationSet"/>'
      .. '<xs:attribute name="block" type="xs:derivationSet"/>'
  ),
  "</xs:element>",
  element(
    "restriction",
    "annotated",
    '<xs:sequence><xs:element name="simpleType" type="xs:localSimpleType" minOccurs="0"/>'
      .. FACETS
      .. '</xs:sequence><xs:attribute name="base" type="xs:QName"/>'
  ),
  element(
    "list",
    "annotated",
    '<xs:sequence><xs:element name="simpleType" type="xs:localSimpleType" minOccurs="0"/>'
      .. '</xs:sequence><xs:attribute name="itemType" type="xs:QName"/>'
  ),
  element(
    "union",
    "annotated",
    '<xs:sequence><xs:element name="simpleType" type="xs:localSimpleType" minOccurs="0" '
      .. 'maxOccurs="unbounded"/></xs:sequence><xs:attribute name="memberTypes"><xs:simpleType>'
      .. '<xs:list itemType="xs:QName"/></xs:simpleType></xs:attribute>'
  ),
  element(
    "simpleContent",
    "annotated",
    "<xs:choice>"
      .. element(
        "restriction",
        "annotated",
        '<xs:sequence><xs:element name="simpleType" type="xs:localSimpleType" minOccurs="0"/>'
          .. FACETS
          .. ATTRIBUTES
          .. '</xs:sequence><xs:attribute name="base" type="xs:QName" use="required"/>'
      )
      .. element(
        "extension",
        "annotated",
        ATTRIBUTES .. '<xs:attribute name="base" type="xs:QName" use="required"/>'
      )
      .. "</xs:choice>"
  ),
  '<xs:complexType name="derivation"><xs:complexContent><xs:extension base="xs:annotated">',
  "<xs:sequence>",
  PARTICLE:gsub('<xs:element ref="xs:group"/>', '<xs:element name="group" type="xs:groupRef"/>'),
  ATTRIBUTES,
  '</xs:sequence><xs:attribute name="base" type="xs:QName" use="required"/>',
  "</xs:extension></xs:complexContent></xs:complexType>",
  element(
    "complexContent",
    "annotated",
    '<xs:choice><xs:element name="restriction" type="xs:derivation"/>'
      .. '<xs:element name="extension" type="xs:derivation"/></xs:choice>'
      .. '<xs:attribute name="mixed" type="xs:boolean"/>'
  ),
  -- declarations
  element(
    "element",
    "annotated",
    [[<xs:group ref="xs:ofElement"/><xs:attribute name="name" type="xs:NCName" use="required"/>
    <xs:attributeGroup ref="xs:valued"/><xs:attribute name="substitutionGroup" type="xs:QName"/>
    <xs:attribute name="nillable" type="xs:boolean" default="false"/>
    <xs:attribute name="abstract" type="xs:boolean" default="false"/>
    <xs:attribute name="final" type="xs:derivationSet"/>
    <xs:attribute name="block" type="xs:blockSet"/>]]
  ),
  element(
    "attribute",
    "annotated",
    [[<xs:sequence><xs:element name="simpleType" type="xs:localSimpleType" minOccurs="0"/>
    </xs:sequence><xs:attribute name="name" type="xs:NCName" use="required"/>
    <xs:attributeGroup ref="xs:valued"/>]]
  ),
  element(
    "attributeGroup",
    "annotated",
    ATTRIBUTES .. '<xs:attribute name="name" type="xs:NCName" use="required"/>'
  ),
  element(
    "group",
    "annotated",
    [[<xs:choice><xs:element ref="xs:all"/><xs:element ref="xs:choice"/>
    <xs:element ref="xs:sequence"/></xs:choice>
    <xs:attribute name="name" type="xs:NCName" use="required"/>]]
  ),
  element(
    "notation",
    "annotated",
    [[<xs:attribute name="name" type="xs:NCName" use="required"/>
    <xs:attribute name="public" type="xs:token"/><xs:attribute name="system" type="xs:anyURI"/>]]
  ),
  -- particles and wildcards
  element(
    "all",
    "annotated",
    [[<xs:sequence><xs:element name="element" type="xs:localElement" minOccurs="0"
    maxOccurs="unbounded"/></xs:sequence>]] .. OCCURS
  ),
  [[<xs:element name="choice" type="xs:explicitGroup"/>
  <xs:element name="sequence" type="xs:explicitGroup"/>
  <xs:complexType name="wildcard"><xs:complexContent><xs:extension base="xs:annotated">
    <xs:attribute name="namespace" type="xs:namespaceList" default="##any"/>
    <xs:attribute name="processContents" default="strict"><xs:simpleType>
    <xs:restriction base="xs:NMTOKEN"><xs:enumeration value="skip"/><xs:enumeration value="lax"/>
    <xs:enumeration value="strict"/></xs:restriction></xs:simpleType></xs:attribute>
    </xs:extension></xs:complexContent></xs:complexType>
  <xs:element name="any">]],
  extending("wildcard", OCCURS),
  [[</xs:element><xs:element name="anyAttribute" type="xs:wildcard"/>]],
  -- identity constraints
  '<xs:element name="unique" type="xs:keybase"/><xs:element name="key" type="xs:keybase"/>',
  element("keyref", "keybase", '<xs:attribute name="refer" type="xs:QName" use="required"/>'),
  element("selector", "annotated", '<xs:attribute name="xpath" type="xs:token" use="required"/>'),
  element("field", "annotated", '<xs:attribute name="xpath" type="xs:token" use="required"/>'),
  -- facets
  facets("minExclusive minInclusive maxExclusive maxInclusive", "xs:string"),
  facets("totalDigits", "xs:positiveInteger"),
  facets("fractionDigits length minLength maxLength", "xs:nonNegativeInteger"),
  facets("enumeration pattern", "xs:string", ""),
  facets("whiteSpace", "xs:NMTOKEN"),
  "</xs:schema>",
})

M.xsi = "<xs:schema "
  .. XS
  .. ' targetNamespace="http://www.w3.org/2001/XMLSchema-instance">'
  .. '<xs:attribute name="nil" type="xs:boolean"/><xs:attribute name="type" type="xs:QName"/>'
  .. '<xs:attribute name="schemaLocation"><xs:simpleType><xs:list itemType="xs:anyURI"/>'
  .. "</xs:simpleType></xs:attribute>"
  .. '<xs:attribute name="noNamespaceSchemaLocation" type="xs:anyURI"/></xs:schema>'

-- The attributes xml:lang, ... for schemas that import their namespace; it is not registered.
M.xml = "<xs:schema "
  .. XS
  .. ' targetNamespace="http://www.w3.org/XML/1998/namespace">'
  .. '<xs:attribute name="lang"><xs:simpleType><xs:union memberTypes="xs:language"><xs:simpleType>'
  .. '<xs:restriction base="xs:string"><xs:enumeration value=""/></xs:restriction>'
  .. "</xs:simpleType></xs:union></xs:simpleType></xs:attribute>"
  .. '<xs:attribute name="space"><xs:simpleType><xs:restriction base="xs:NCName">'
  .. '<xs:enumeration value="default"/><xs:enumeration value="preserve"/></xs:restriction>'
  .. '</xs:simpleType></xs:attribute><xs:attribute name="base" type="xs:anyURI"/>'
  .. '<xs:attribute name="id" type="xs:ID"/></xs:schema>'

local function enumeration(name, list)
  local out = {}
  for w in list:gmatch("[^|]+") do
    out[#out + 1] = ('<xs:enumeration value="%s"/>'):format(w)
  end
  return ('<xs:simpleType name="%s"><xs:restriction base="xs:string">'):format(name)
    .. table.concat(out)
    .. "</xs:restriction></xs:simpleType>"
end

local function attributes(names, t)
  local out = {}
  for name in names:gmatch("%S+") do
    out[#out + 1] = ('<xs:attribute name="%s" type="%s"/>'):format(name, t)
  end
  return table.concat(out)
end

M.sqlxml = table.concat({
  "<xs:schema ",
  XS,
  ' xmlns:s="http://standards.iso.org/iso/9075/2003/sqlxml"',
  ' targetNamespace="http://standards.iso.org/iso/9075/2003/sqlxml">',
  enumeration("kindKeyword", "PREDEFINED|DOMAIN|ROW|DISTINCT|ARRAY|MULTISET"),
  enumeration(
    "typeKeyword",
    "CHAR|VARCHAR|CLOB|BLOB|NUMERIC|DECIMAL|INTEGER|SMALLINT|BIGINT|FLOAT|REAL|DOUBLE PRECISION|"
      .. "BOOLEAN|DATE|TIME|TIME WITH TIME ZONE|TIMESTAMP|TIMESTAMP WITH TIME ZONE|INTERVAL YEAR|"
      .. "INTERVAL YEAR TO MONTH|INTERVAL MONTH|INTERVAL DAY|INTERVAL DAY TO HOUR|"
      .. "INTERVAL DAY TO MINUTE|INTERVAL DAY TO SECOND|INTERVAL HOUR|INTERVAL HOUR TO MINUTE|"
      .. "INTERVAL HOUR TO SECOND|INTERVAL MINUTE|INTERVAL MINUTE TO SECOND|INTERVAL SECOND|XML"
  ),
  enumeration("objectType", "CATALOG|SCHEMA|BASE TABLE|VIEWED TABLE|CHARACTER SET|COLLATION"),
  '<xs:complexType name="fieldType">',
  attributes("name mappedType", "xs:string"),
  "</xs:complexType>",
  '<xs:element name="sqltype"><xs:complexType><xs:sequence>',
  '<xs:element name="field" type="s:fieldType" minOccurs="0" maxOccurs="unbounded"/>',
  "</xs:sequence>",
  attributes("kind", "s:kindKeyword"),
  attributes("name", "s:typeKeyword"),
  attributes(
    "length maxLength precision scale maxExponent minExponent userPrecision leadingPrecision "
      .. "maxElements",
    "xs:integer"
  ),
  attributes(
    "characterSetName collation catalogName schemaName domainName typeName mappedType "
      .. "mappedElementType",
    "xs:string"
  ),
  attributes("final", "xs:boolean"),
  '</xs:complexType></xs:element><xs:element name="sqlname"><xs:complexType>',
  '<xs:attribute name="type" type="s:objectType" use="required"/>',
  attributes("catalogName schemaName localName", "xs:string"),
  "</xs:complexType></xs:element></xs:schema>",
})

return M
