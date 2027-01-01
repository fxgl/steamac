#version 450
#extension GL_KHR_shader_subgroup_ballot : require
// Each invocation waits in a loop for the ballot of its group, in a branch helpers do not take
layout(location = 0) flat in uint id;
layout(std430, binding = 0) buffer B { uint ran, left_out, endless; };
void main()
{
	if (!gl_HelperInvocation) {
		const uint group = id ^ (uint(gl_FragCoord.x) / 4) ^ (uint(gl_FragCoord.y) / 4 * 7);
		uvec4 ballot = uvec4(0);
		uint turns = 0;
		for (; turns < 256; turns++) {
			const uint turn = subgroupBroadcastFirst(group);
			ballot = subgroupBallot(turn == group);
			if (turn == group)
				break;
		}
		atomicAdd(ran, 1);
		if (!subgroupBallotBitExtract(ballot, gl_SubgroupInvocationID))
			atomicAdd(left_out, 1);
		if (turns == 256)
			atomicAdd(endless, 1);
	}
}
