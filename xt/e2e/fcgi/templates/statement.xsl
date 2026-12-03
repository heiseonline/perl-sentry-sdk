<?xml version="1.0" encoding="UTF-8"?>
<xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
  <xsl:output method="html"/>
  <xsl:template match="/statement">
    <h1>Statement for <xsl:value-of select="@customer"/></h1>
    <ul>
      <xsl:for-each select="order">
        <li>Order <xsl:value-of select="@id"/>: <xsl:value-of select="@total"/></li>
      </xsl:for-each>
    </ul>
  </xsl:template>
</xsl:stylesheet>
