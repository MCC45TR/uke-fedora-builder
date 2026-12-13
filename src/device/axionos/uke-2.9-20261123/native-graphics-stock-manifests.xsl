<?xml version="1.0" encoding="UTF-8"?>
<!-- SPDX-License-Identifier: MIT. Preserve the independent Qualcomm HALs. -->
<xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform">
    <xsl:template match="@*|node()">
        <xsl:copy><xsl:apply-templates select="@*|node()"/></xsl:copy>
    </xsl:template>
    <xsl:template match="manifest/hal[name='android.hardware.graphics.composer3'
                                  or name='android.hardware.graphics.mapper'
                                  or name='vendor.qti.hardware.display.config']"/>
</xsl:stylesheet>
