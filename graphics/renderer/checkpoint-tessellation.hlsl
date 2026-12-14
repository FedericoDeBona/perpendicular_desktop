struct ControlPoint {
    float4 position : POSITION;
};

struct TessFactors {
    float edge[3] : SV_TessFactor;
    float inside : SV_InsideTessFactor;
};

TessFactors patch_constants(InputPatch<ControlPoint, 3> patch)
{
    TessFactors result;
    result.edge[0] = 1.0;
    result.edge[1] = 1.0;
    result.edge[2] = 1.0;
    result.inside = 1.0;
    return result;
}

[domain("tri")]
[partitioning("integer")]
[outputtopology("triangle_cw")]
[outputcontrolpoints(3)]
[patchconstantfunc("patch_constants")]
ControlPoint hull_main(InputPatch<ControlPoint, 3> patch, uint id : SV_OutputControlPointID)
{
    return patch[id];
}

[domain("tri")]
float4 domain_main(TessFactors factors, float3 barycentric : SV_DomainLocation,
                   const OutputPatch<ControlPoint, 3> patch) : SV_Position
{
    return patch[0].position * barycentric.x +
           patch[1].position * barycentric.y +
           patch[2].position * barycentric.z;
}
